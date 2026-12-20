import Darwin
import Foundation
import Testing

@testable import BouncerMac

private struct RecordedUnixRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

private final class MockUnixHTTPServer: @unchecked Sendable {
    let socketPath: String
    private let listenFD: Int32
    private let handler: @Sendable (RecordedUnixRequest) -> Data
    private let queue = DispatchQueue(label: "xyz.databeets.bouncer.tests.mock-unix-server")
    private let lock = NSLock()
    private var _requests: [RecordedUnixRequest] = []
    private var stopped = false

    var requests: [RecordedUnixRequest] {
        lock.withLock { _requests }
    }

    init(handler: @escaping @Sendable (RecordedUnixRequest) -> Data) throws {
        // Keep path short so it always fits within sockaddr_un.sun_path (104 bytes on macOS)
        let shortID = UUID().uuidString.prefix(8)
        let path = "/tmp/bouncer-test-\(shortID).sock"
        self.socketPath = path
        self.handler = handler
        _ = Darwin.unlink(path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "MockUnixHTTPServer", code: Int(errno))
        }
        self.listenFD = fd

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() {
                rawBuf[i] = b
            }
        }

        let bindOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindOK == 0 else {
            _ = Darwin.close(fd)
            throw NSError(domain: "MockUnixHTTPServer", code: Int(errno))
        }
        guard Darwin.listen(fd, 8) == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(path)
            throw NSError(domain: "MockUnixHTTPServer", code: Int(errno))
        }

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        _ = Darwin.close(listenFD)
        _ = Darwin.unlink(socketPath)
    }

    deinit {
        stop()
    }

    private func acceptLoop() {
        while true {
            let isStopped = lock.withLock { stopped }
            if isStopped { break }

            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }

            handleConnection(clientFD)
        }
    }

    private func handleConnection(_ clientFD: Int32) {
        defer { _ = Darwin.close(clientFD) }

        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?
        var expectedBodyLength = 0

        while true {
            let n = buf.withUnsafeMutableBytes { rawBuf in
                Darwin.recv(clientFD, rawBuf.baseAddress, rawBuf.count, 0)
            }
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])

            if headerEnd == nil, let found = raw.range(of: separator) {
                headerEnd = found
                let headerStr = String(data: raw[raw.startIndex..<found.lowerBound], encoding: .utf8) ?? ""
                for line in headerStr.components(separatedBy: "\r\n").dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        if k == "content-length", let len = Int(v) {
                            expectedBodyLength = len
                        }
                    }
                }
            }

            if let end = headerEnd {
                let bodyCount = raw.distance(from: end.upperBound, to: raw.endIndex)
                if bodyCount >= expectedBodyLength {
                    break
                }
            }
        }

        guard let end = headerEnd else { return }
        let headerText = String(data: raw[raw.startIndex..<end.lowerBound], encoding: .utf8) ?? ""
        let lines = headerText.components(separatedBy: "\r\n")
        let reqLine = lines.first?.split(separator: " ") ?? []
        let method = reqLine.count > 0 ? String(reqLine[0]) : ""
        let path = reqLine.count > 1 ? String(reqLine[1]) : ""
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        let body = Data(raw[end.upperBound..<raw.endIndex].prefix(expectedBodyLength))
        let recorded = RecordedUnixRequest(method: method, path: path, headers: headers, body: body)
        lock.withLock { _requests.append(recorded) }

        let responseBytes = handler(recorded)
        responseBytes.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let sent = Darwin.send(clientFD, base.advanced(by: offset), rawBuf.count - offset, 0)
                if sent <= 0 { break }
                offset += sent
            }
        }
    }

    static func jsonResponse(status: Int = 200, reason: String = "OK", json: String) -> Data {
        let body = Data(json.utf8)
        let header = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: application/json",
            "Content-Length: \(body.count)",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")
        var out = Data(header.utf8)
        out.append(body)
        return out
    }
}

@Suite("BouncerMac Unix Socket & API Tests")
struct BouncerMacTests {
    @Test("Default socket path honors BOUNCER_SOCKET, XDG_STATE_HOME, and fallback")
    func socketPathResolution() {
        let home = "/Users/tester"

        let fallback = UnixSocketHTTPClient.defaultSocketPath(environment: [:], homeDirectory: home)
        #expect(fallback == "/Users/tester/.local/state/databeets/bouncer.sock")

        let xdg = UnixSocketHTTPClient.defaultSocketPath(
            environment: ["XDG_STATE_HOME": "~/custom-state"],
            homeDirectory: home
        )
        #expect(xdg == "/Users/tester/custom-state/databeets/bouncer.sock")

        let override = UnixSocketHTTPClient.defaultSocketPath(
            environment: [
                "XDG_STATE_HOME": "/ignored",
                "BOUNCER_SOCKET": "~/run/custom-bouncer.sock",
            ],
            homeDirectory: home
        )
        #expect(override == "/Users/tester/run/custom-bouncer.sock")
    }

    @Test("Missing Unix socket surfaces offline socketNotFound error")
    func missingSocketReportsOffline() async {
        let client = UnixSocketHTTPClient(socketPath: "/tmp/bouncer-does-not-exist-\(UUID().uuidString).sock")
        do {
            _ = try await client.send(method: "GET", path: "/admin/overview")
            Issue.record("Expected socketNotFound error")
        } catch let error as UnixSocketHTTPError {
            #expect(error.isOffline == true)
            if case .socketNotFound = error {
                // expected
            } else {
                Issue.record("Expected socketNotFound, got \(error)")
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Full BouncerAPI round-trip over AF_UNIX mock socket")
    func apiRoundTripOverUnixSocket() async throws {
        let server = try MockUnixHTTPServer { req in
            switch (req.method, req.path) {
            case ("GET", "/admin/overview"):
                return MockUnixHTTPServer.jsonResponse(
                    json: """
                    {
                      "server_time": 1797600000.0,
                      "overall_status": "warning",
                      "allow_dynamic_providers": true,
                      "token_store_backend": "keychain",
                      "providers": [
                        {
                          "provider": "github",
                          "owner": "dmitry",
                          "auth_mode": "oauth",
                          "status": "healthy",
                          "needs_auth": false,
                          "expires_in_seconds": 82800.0,
                          "refresh_count": 2,
                          "has_refresh_token": true,
                          "can_refresh": true,
                          "save_pending": false,
                          "discovery_error": null,
                          "tools": {"total": 14, "read_only": 10, "write": 4}
                        },
                        {
                          "provider": "linear",
                          "owner": "dmitry",
                          "auth_mode": "oauth",
                          "status": "expired",
                          "needs_auth": true,
                          "expires_in_seconds": -12.0,
                          "has_refresh_token": false,
                          "can_refresh": false,
                          "save_pending": true,
                          "save_error": "keychain locked",
                          "discovery_error": "upstream 503",
                          "tools": {"total": 6, "read_only": 6, "write": 0}
                        }
                      ],
                      "grants": [
                        {
                          "grant_id": "grt_abc123",
                          "name": "claude-code",
                          "persistent": true,
                          "owner": "dmitry",
                          "allowed_tools": ["*"],
                          "allowed_providers": ["github", "linear"],
                          "mode": "shadow",
                          "expires_at": null,
                          "expires_in_seconds": null,
                          "revoked": false,
                          "last_seen_client": "claude-code/1.0"
                        },
                        {
                          "grant_id": "grt_old",
                          "name": "expired-agent",
                          "mode": "readonly",
                          "revoked": true
                        }
                      ],
                      "summary": {
                        "allowed": 42,
                        "shadowed": 5,
                        "denied": 1,
                        "needs_auth": 0,
                        "error": 0,
                        "total": 48
                      }
                    }
                    """
                )

            case ("PATCH", "/admin/grants/grt_abc123"):
                return MockUnixHTTPServer.jsonResponse(
                    json: """
                    {
                      "grant_id": "grt_abc123",
                      "name": "claude-code",
                      "persistent": true,
                      "allowed_providers": ["github", "linear"],
                      "mode": "live",
                      "revoked": false,
                      "last_seen_client": "claude-code/1.0"
                    }
                    """
                )

            case ("POST", "/admin/providers/github/refresh"):
                return MockUnixHTTPServer.jsonResponse(
                    json: """
                    {
                      "refreshed": true,
                      "provider": "github",
                      "owner": "dmitry",
                      "status": "healthy",
                      "expires_in_seconds": 86400.0,
                      "refresh_count": 3,
                      "has_refresh_token": true,
                      "can_refresh": true,
                      "save_pending": false
                    }
                    """
                )

            case ("POST", "/admin/ui/login-code"):
                return MockUnixHTTPServer.jsonResponse(
                    json: """
                    {
                      "code": "one-time-code-xyz",
                      "login_url": "http://127.0.0.1:8090/login?code=one-time-code-xyz",
                      "expires_in_seconds": 60
                    }
                    """
                )

            default:
                return MockUnixHTTPServer.jsonResponse(
                    status: 404,
                    reason: "Not Found",
                    json: #"{"error":"not found"}"#
                )
            }
        }
        defer { server.stop() }

        let api = BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 5.0)

        let overview = try await api.fetchOverview()
        #expect(overview.overallStatus == "warning")
        #expect(overview.providers.count == 2)
        #expect(overview.activeGrants.count == 1)
        #expect(overview.activeGrants[0].displayName == "claude-code")
        #expect(overview.activeGrants[0].mode == .shadow)
        #expect(overview.activeGrants[0].lastSeenClient == "claude-code/1.0")
        #expect(overview.providers[0].canRefresh == true)
        #expect(overview.providers[0].tools.total == 14)
        #expect(overview.providers[1].requiresAttention == true)
        #expect(overview.providers[1].savePending == true)
        #expect(overview.providers[1].discoveryError == "upstream 503")
        #expect(overview.hasAttentionAlert == true)
        #expect(overview.hasCriticalAlert == true)
        #expect(overview.summary.allowed == 42)
        #expect(overview.summary.shadowed == 5)

        let updatedGrant = try await api.updateGrantMode(grantID: "grt_abc123", mode: .live)
        #expect(updatedGrant.mode == .live)

        let refreshed = try await api.refreshProvider(name: "github", owner: "dmitry")
        #expect(refreshed.refreshed == true)
        #expect(refreshed.refreshCount == 3)
        #expect(refreshed.status == "healthy")

        let login = try await api.mintUILoginCode()
        #expect(login.code == "one-time-code-xyz")
        #expect(login.loginUrl == "http://127.0.0.1:8090/login?code=one-time-code-xyz")

        // Verify HTTP headers sent over Unix socket
        let reqs = server.requests
        #expect(reqs.count == 4)
        #expect(reqs[0].headers["host"] == "localhost")
        #expect(reqs[0].headers["connection"] == "close")
        let patchBody = try JSONDecoder().decode([String: String].self, from: reqs[1].body)
        #expect(patchBody["mode"] == "live")
    }

    @Test("Chunked transfer encoding is decoded cleanly")
    func chunkedTransferEncoding() throws {
        let lines = [
            "HTTP/1.1 200 OK",
            "Transfer-Encoding: chunked",
            "Content-Type: application/json",
            "",
            "9",
            "{\"status\"",
            "6",
            ":\"ok\"}",
            "0",
            "",
            "",
        ]
        let raw = Data(lines.joined(separator: "\r\n").utf8)
        let parsed = try UnixSocketHTTPClient.parseHTTPResponse(raw)
        #expect(parsed.statusCode == 200)
        #expect(String(data: parsed.body, encoding: .utf8) == #"{"status":"ok"}"#)
    }

    @Test("Expiry countdown formatting produces compact labels")
    func expiryCountdownFormatting() {
        #expect(BouncerFormatting.expiryCountdown(seconds: nil) == nil)
        #expect(BouncerFormatting.expiryCountdown(seconds: -5) == "expired")
        #expect(BouncerFormatting.expiryCountdown(seconds: 30) == "<1m")
        #expect(BouncerFormatting.expiryCountdown(seconds: 1500) == "25m")
        #expect(BouncerFormatting.expiryCountdown(seconds: 82800) == "23h")
        #expect(BouncerFormatting.expiryCountdown(seconds: 259200) == "3d")
    }
}
