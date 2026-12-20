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
    let directoryPath: String
    let socketPath: String
    private let listenFD: Int32
    private let handler: (@Sendable (RecordedUnixRequest) -> Data)?
    private let rawHandler: (@Sendable (Int32) -> Void)?
    private let queue = DispatchQueue(label: "xyz.databeets.bouncer.tests.mock-unix-server", attributes: .concurrent)
    private let lock = NSLock()
    private var _requests: [RecordedUnixRequest] = []
    private var stopped = false

    var requests: [RecordedUnixRequest] {
        lock.withLock { _requests }
    }

    convenience init(
        dirMode: mode_t = 0o700,
        sockMode: mode_t = 0o600,
        handler: @escaping @Sendable (RecordedUnixRequest) -> Data
    ) throws {
        try self.init(dirMode: dirMode, sockMode: sockMode, rawHandler: nil, requestHandler: handler)
    }

    convenience init(
        dirMode: mode_t = 0o700,
        sockMode: mode_t = 0o600,
        rawHandler: @escaping @Sendable (Int32) -> Void
    ) throws {
        try self.init(dirMode: dirMode, sockMode: sockMode, rawHandler: rawHandler, requestHandler: nil)
    }

    private init(
        dirMode: mode_t,
        sockMode: mode_t,
        rawHandler: (@Sendable (Int32) -> Void)?,
        requestHandler: (@Sendable (RecordedUnixRequest) -> Data)?
    ) throws {
        // Keep path short so it always fits within sockaddr_un.sun_path (104 bytes on macOS),
        // and use /private/tmp so the parent directory is never a symlink.
        let shortID = UUID().uuidString.prefix(8).lowercased()
        let dir = "/private/tmp/bnc-\(shortID)"
        guard Darwin.mkdir(dir, dirMode) == 0 else {
            throw NSError(domain: "MockUnixHTTPServer", code: Int(errno))
        }
        guard Darwin.chmod(dir, dirMode) == 0 else {
            _ = Darwin.rmdir(dir)
            throw NSError(domain: "MockUnixHTTPServer", code: Int(errno))
        }

        let path = "\(dir)/b.sock"
        self.directoryPath = dir
        self.socketPath = path
        self.handler = requestHandler
        self.rawHandler = rawHandler
        _ = Darwin.unlink(path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            _ = Darwin.rmdir(dir)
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
            _ = Darwin.rmdir(dir)
            throw NSError(domain: "MockUnixHTTPServer", code: Int(errno))
        }
        guard Darwin.chmod(path, sockMode) == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(path)
            _ = Darwin.rmdir(dir)
            throw NSError(domain: "MockUnixHTTPServer", code: Int(errno))
        }
        guard Darwin.listen(fd, 8) == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(path)
            _ = Darwin.rmdir(dir)
            throw NSError(domain: "MockUnixHTTPServer", code: Int(errno))
        }

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        let alreadyStopped = lock.withLock { () -> Bool in
            if stopped { return true }
            stopped = true
            return false
        }
        if alreadyStopped { return }
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        _ = Darwin.close(listenFD)
        _ = Darwin.unlink(socketPath)
        _ = Darwin.rmdir(directoryPath)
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
            // The client may hang up early (for example on an oversized reply); never die of SIGPIPE.
            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            if let rawHandler {
                queue.async {
                    defer { _ = Darwin.close(clientFD) }
                    rawHandler(clientFD)
                }
            } else {
                handleConnection(clientFD)
            }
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

        guard let handler else { return }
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

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool

    init(_ value: Bool = false) {
        _value = value
    }

    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

@Suite("BouncerMac Unix Socket & API Tests")
struct BouncerMacTests {
    @Test("G6: default socket path comes only from the default bouncer.toml, never from the environment")
    func socketPathResolution() throws {
        let tmpHome = "/private/tmp/bouncer-home-\(UUID().uuidString.prefix(8))"
        let configDir = "\(tmpHome)/.config/databeets"
        try FileManager.default.createDirectory(atPath: configDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpHome) }

        // Hostile overrides in the process environment, as `open -n --env ...` would set them (G6).
        let decoyConfigDir = "\(tmpHome)/decoy/databeets"
        try FileManager.default.createDirectory(atPath: decoyConfigDir, withIntermediateDirectories: true)
        try "[server]\nsocket_path = \"/private/tmp/agent-decoy.sock\"\n"
            .write(toFile: "\(decoyConfigDir)/bouncer.toml", atomically: true, encoding: .utf8)
        let overrides = [
            "BOUNCER_SOCKET": "/private/tmp/agent-socket.sock",
            "BOUNCER_CONFIG": "\(decoyConfigDir)/bouncer.toml",
            "XDG_CONFIG_HOME": "\(tmpHome)/decoy",
            "XDG_STATE_HOME": "\(tmpHome)/decoy-state",
        ]
        let saved = overrides.keys.map { ($0, ProcessInfo.processInfo.environment[$0]) }
        for (k, v) in overrides { setenv(k, v, 1) }
        defer {
            for (k, v) in saved {
                if let v { setenv(k, v, 1) } else { unsetenv(k) }
            }
        }

        // No bouncer.toml yet -> the default socket under ~/.local/state
        let fallback = UnixSocketHTTPClient.defaultSocketPath(homeDirectory: tmpHome)
        #expect(fallback == "\(tmpHome)/.local/state/databeets/bouncer.sock")
        #expect(UnixSocketHTTPClient.defaultConfigPath(homeDirectory: tmpHome) == "\(configDir)/bouncer.toml")

        // Write bouncer.toml with [server] socket_path + decoy in another section + comment
        let toml = """
        # socket_path = "/ignored/comment.sock"
        [providers.github]
        socket_path = "/ignored/provider.sock"

        [server]
        host = "127.0.0.1"
        socket_path = "~/toml-state/custom.sock" # inline comment
        """
        try toml.write(toFile: "\(configDir)/bouncer.toml", atomically: true, encoding: .utf8)

        let fromToml = UnixSocketHTTPClient.defaultSocketPath(homeDirectory: tmpHome)
        #expect(fromToml == "\(tmpHome)/toml-state/custom.sock")

        // An explicit socket path (as tests inject it) is still honoured.
        #expect(UnixSocketHTTPClient(socketPath: "/private/tmp/x/b.sock").socketPath == "/private/tmp/x/b.sock")
    }

    @Test("Missing Unix socket surfaces offline socketNotFound error")
    func missingSocketReportsOffline() async {
        let client = UnixSocketHTTPClient(socketPath: "/private/tmp/bouncer-does-not-exist-\(UUID().uuidString)/b.sock")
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
                          "effective_mode": "live",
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
        #expect(overview.activeGrants[0].effectiveMode == .live)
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

    // MARK: - T11: Login URL validation, socket trust & text sanitization

    @Test("T11: validateLoginURL accepts only strict loopback /login?code= and /#code= URLs")
    func validateLoginURLStrictness() {
        // Valid URLs
        let valid = [
            "http://127.0.0.1:8090/login?code=abc123",
            "https://127.0.0.1:8443/login?code=one_time-code.v1~ok",
            "http://localhost:8090/login?code=xyz",
            "http://[::1]:8090/login?code=ipv6code",
            "http://127.0.0.1:8090/#code=fragCode_123",
            "https://[::1]:9000/#code=fragIPv6",
            "http://localhost:8090/#code=fragLocal",
        ]
        for raw in valid {
            #expect(validateLoginURL(raw) != nil, "Expected valid login URL: \(raw)")
        }

        // Rejected URLs
        let invalid = [
            "",
            "file:///tmp/x.command",
            "file:///Applications/Calculator.app",
            "javascript:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "ssh://127.0.0.1:8090/login?code=1",
            "https://evil.com/login?code=1",
            "http://127.0.0.1.evil.com:8090/login?code=1",
            "http://user@127.0.0.1:8090/login?code=1",
            "http://user:pass@127.0.0.1:8090/login?code=1",
            "http://127.0.0.1/login?code=1",
            "http://localhost/login?code=1",
            "http://[::1]/login?code=1",
            "http://127.0.0.1:8090/admin?code=1",
            "http://127.0.0.1:8090/login/extra?code=1",
            "http://127.0.0.1:8090/login?code=1&redirect=https://evil.com",
            "http://127.0.0.1:8090/login?other=1",
            "http://127.0.0.1:8090/login?code=",
            "http://127.0.0.1:8090/login?code=1#extra",
            "http://127.0.0.1:8090/#code=1&extra=2",
            "http://127.0.0.1:8090/?q=1#code=1",
            "http://127.0.0.1:8090/login?code=abc\n",
            "http://127.0.0.1:8090/login?code=abc\u{00}",
            "http://127.0.0.1:8090\\@evil.com/login?code=1",
            "http://localhost:8090/%6cogin?code=x",
            "http://127.0.0.1:8090/login?code=%41",
            "http://127.0.0.1:8090/#code=%41",
        ]
        for raw in invalid {
            #expect(validateLoginURL(raw) == nil, "Expected invalid login URL to be rejected: \(raw)")
        }
    }

    @Test("T11: openWebUI refuses unsafe login URLs from fake server and never calls NSWorkspace.open")
    @MainActor
    func openWebUIRefusesUnsafeLoginURLs() async throws {
        let unsafePayloads = [
            "file:///tmp/evil.command",
            "javascript:alert(1)",
            "https://evil.com/login?code=1",
            "http://user@127.0.0.1:8090/login?code=1",
        ]

        for badURL in unsafePayloads {
            let server = try MockUnixHTTPServer { _ in
                MockUnixHTTPServer.jsonResponse(
                    json: #"{"code":"x","login_url":"\#(badURL)"}"#
                )
            }
            defer { server.stop() }

            var opened: [URL] = []
            let model = BouncerAppModel(
                api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 2.0),
                serviceManager: ServiceManagerKind.none,
                openURLHandler: { url in
                    opened.append(url)
                    return true
                }
            )
            await model.openWebUI()
            #expect(opened.isEmpty, "Must never open unsafe URL: \(badURL)")
            #expect(model.errorBanner?.contains("Refused") == true)
        }

        // Valid loopback URL succeeds
        let goodServer = try MockUnixHTTPServer { _ in
            MockUnixHTTPServer.jsonResponse(
                json: #"{"code":"good123","login_url":"http://127.0.0.1:8090/login?code=good123"}"#
            )
        }
        defer { goodServer.stop() }

        var openedGood: [URL] = []
        let goodModel = BouncerAppModel(
            api: BouncerAPI(socketPath: goodServer.socketPath, timeoutSeconds: 2.0),
            serviceManager: ServiceManagerKind.none,
            openURLHandler: { url in
                openedGood.append(url)
                return true
            }
        )
        await goodModel.openWebUI()
        #expect(openedGood.count == 1)
        #expect(openedGood[0].absoluteString == "http://127.0.0.1:8090/login?code=good123")
        #expect(goodModel.errorBanner == nil)
    }

    @Test("T11: socket in 0755 directory is refused before connect")
    func socketInPermissiveDirectoryRefused() async throws {
        let server = try MockUnixHTTPServer(dirMode: 0o755, sockMode: 0o600) { _ in
            MockUnixHTTPServer.jsonResponse(json: #"{"status":"ok"}"#)
        }
        defer { server.stop() }

        let client = UnixSocketHTTPClient(socketPath: server.socketPath, timeoutSeconds: 2.0)
        do {
            _ = try await client.send(method: "GET", path: "/health")
            Issue.record("Expected untrustedSocket error for 0755 directory")
        } catch let error as UnixSocketHTTPError {
            if case .untrustedSocket(let detail) = error {
                #expect(detail.contains("permissions"))
            } else {
                Issue.record("Expected untrustedSocket, got \(error)")
            }
        }
    }

    @Test("T11: socket with 0644 permissions is refused before connect")
    func socketWithPermissiveModeRefused() async throws {
        let server = try MockUnixHTTPServer(dirMode: 0o700, sockMode: 0o644) { _ in
            MockUnixHTTPServer.jsonResponse(json: #"{"status":"ok"}"#)
        }
        defer { server.stop() }

        let client = UnixSocketHTTPClient(socketPath: server.socketPath, timeoutSeconds: 2.0)
        do {
            _ = try await client.send(method: "GET", path: "/health")
            Issue.record("Expected untrustedSocket error for 0644 socket")
        } catch let error as UnixSocketHTTPError {
            if case .untrustedSocket(let detail) = error {
                #expect(detail.contains("permissions"))
            } else {
                Issue.record("Expected untrustedSocket, got \(error)")
            }
        }
    }

    @Test("T11: symlink socket and symlink parent directory are refused before connect")
    func symlinkSocketAndDirectoryRefused() async throws {
        let server = try MockUnixHTTPServer(dirMode: 0o700, sockMode: 0o600) { _ in
            MockUnixHTTPServer.jsonResponse(json: #"{"status":"ok"}"#)
        }
        defer { server.stop() }

        // 1. Symlink at socket path inside a 0700 directory
        let symlinkSock = "\(server.directoryPath)/link.sock"
        #expect(Darwin.symlink(server.socketPath, symlinkSock) == 0)
        defer { _ = Darwin.unlink(symlinkSock) }

        let sockLinkClient = UnixSocketHTTPClient(socketPath: symlinkSock, timeoutSeconds: 2.0)
        do {
            _ = try await sockLinkClient.send(method: "GET", path: "/health")
            Issue.record("Expected untrustedSocket error for symlink socket")
        } catch let error as UnixSocketHTTPError {
            if case .untrustedSocket(let detail) = error {
                #expect(detail.contains("symlink"))
            } else {
                Issue.record("Expected untrustedSocket, got \(error)")
            }
        }

        // 2. Symlink at parent directory path
        let symlinkDir = "/private/tmp/bnc-link-\(UUID().uuidString.prefix(8).lowercased())"
        #expect(Darwin.symlink(server.directoryPath, symlinkDir) == 0)
        defer { _ = Darwin.unlink(symlinkDir) }

        let dirLinkClient = UnixSocketHTTPClient(socketPath: "\(symlinkDir)/b.sock", timeoutSeconds: 2.0)
        do {
            _ = try await dirLinkClient.send(method: "GET", path: "/health")
            Issue.record("Expected untrustedSocket error for symlink parent directory")
        } catch let error as UnixSocketHTTPError {
            if case .untrustedSocket(let detail) = error {
                #expect(detail.contains("symlink"))
            } else {
                Issue.record("Expected untrustedSocket, got \(error)")
            }
        }
    }

    @Test("T11: sanitizeDisplayText strips control, BiDi, and zero-width chars and enforces maxLength")
    func sanitizeDisplayTextBehavior() {
        let hostile = "safe\u{0000}\u{0007}\u{001B}\u{007F}\u{202E}txt\u{2066}\u{2069}\u{200E}\u{200F}\u{061C}\u{200B}\u{200C}\u{200D}\u{FEFF}_end"
        #expect(sanitizeDisplayText(hostile) == "safetxt_end")

        let longText = String(repeating: "A", count: 200)
        let capped = sanitizeDisplayText(longText, maxLength: 32)
        #expect(capped.count == 32)
        #expect(capped.hasSuffix("…"))
    }

    // MARK: - T12: Minimal child environment

    @Test("T12: ServiceLauncher.minimalEnvironment excludes DYLD_*, BASH_ENV, HOMEBREW_*")
    func minimalChildEnvironment() {
        let env = ServiceLauncher.minimalEnvironment(home: "/Users/tester")
        #expect(env == [
            "HOME": "/Users/tester",
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "LANG": "en_US.UTF-8",
        ])
        for key in env.keys {
            #expect(!key.hasPrefix("DYLD_"))
            #expect(key != "BASH_ENV")
            #expect(!key.hasPrefix("HOMEBREW_"))
        }
    }

    // MARK: - T21 + F8: Overall deadline, 2 MiB cap, resilient GrantMode, stale state, light polling, F8 detection

    @Test("T21: trickling Unix socket peer aborts within overall request deadline")
    func tricklingPeerAbortsWithinDeadline() async throws {
        let server = try MockUnixHTTPServer(rawHandler: { clientFD in
            var buf = [UInt8](repeating: 0, count: 4096)
            _ = Darwin.recv(clientFD, &buf, buf.count, 0)
            // Send 1 byte every 0.25s for up to 2.5s; 0.6s deadline must abort well before completion.
            for _ in 0..<10 {
                let sent = "X".withCString { Darwin.send(clientFD, $0, 1, 0) }
                if sent <= 0 { break }
                usleep(250_000)
            }
        })
        defer { server.stop() }

        let client = UnixSocketHTTPClient(socketPath: server.socketPath, timeoutSeconds: 0.6)
        let start = ContinuousClock.now
        do {
            _ = try await client.send(method: "GET", path: "/admin/overview")
            Issue.record("Expected timeout from trickling peer")
        } catch let error as UnixSocketHTTPError {
            #expect(error == .timeout)
        }
        let elapsed = start.duration(to: ContinuousClock.now)
        let (sec, atto) = elapsed.components
        let elapsedSeconds = Double(sec) + Double(atto) / 1e18
        #expect(elapsedSeconds < 1.1, "Trickling peer held request for \(elapsedSeconds)s (limit < 1.1s)")
    }

    @Test("T21: response body exceeding 2 MiB is rejected cleanly")
    func oversizedResponseRejected() async throws {
        let oversizeCount = (2 * 1024 * 1024) + 4096
        let server = try MockUnixHTTPServer(rawHandler: { clientFD in
            var buf = [UInt8](repeating: 0, count: 4096)
            _ = Darwin.recv(clientFD, &buf, buf.count, 0)
            let header = "HTTP/1.1 200 OK\r\nContent-Length: \(oversizeCount)\r\nConnection: close\r\n\r\n"
            _ = header.withCString { Darwin.send(clientFD, $0, strlen($0), 0) }
            let chunk = [UInt8](repeating: UInt8(ascii: "A"), count: 32 * 1024)
            var remaining = oversizeCount
            while remaining > 0 {
                let toSend = min(remaining, chunk.count)
                let sent = chunk.withUnsafeBytes { rawBuf -> Int in
                    Darwin.send(clientFD, rawBuf.baseAddress, toSend, 0)
                }
                if sent <= 0 { break }
                remaining -= sent
            }
        })
        defer { server.stop() }

        let client = UnixSocketHTTPClient(socketPath: server.socketPath, timeoutSeconds: 5.0)
        do {
            _ = try await client.send(method: "GET", path: "/admin/overview")
            Issue.record("Expected oversized response to be rejected")
        } catch let error as UnixSocketHTTPError {
            if case .malformedResponse(let detail) = error {
                #expect(detail.contains("2 MiB"))
            } else {
                Issue.record("Expected malformedResponse, got \(error)")
            }
        }
    }

    @Test("T21: unknown GrantMode decodes to .unknown without breaking overview decoding")
    func unknownGrantModeDecodesCleanly() throws {
        let json = """
        {
          "providers": [],
          "grants": [
            {"grant_id": "a", "mode": "live"},
            {"grant_id": "b", "mode": "deny", "effective_mode": "readonly"},
            {"grant_id": "c", "mode": "future_custom_mode"}
          ]
        }
        """
        let decoded = try JSONDecoder().decode(OverviewResponse.self, from: Data(json.utf8))
        #expect(decoded.grants.count == 3)
        #expect(decoded.grants[0].mode == .live)
        #expect(decoded.grants[1].mode == .unknown("deny"))
        #expect(decoded.grants[1].effectiveMode == .readonly)
        #expect(decoded.grants[2].mode == .unknown("future_custom_mode"))
        #expect(decoded.grants[2].mode.isKnown == false)
    }

    @Test("T21: TOML parser handles literal strings, basic strings, comments, and sections")
    func tomlSocketPathParsing() {
        let basic = """
        [server]
        socket_path = "/var/run/bouncer.sock"
        """
        #expect(UnixSocketHTTPClient.parseSocketPathFromTOML(basic) == "/var/run/bouncer.sock")

        let literal = """
        [server]
        socket_path = '~/my-state/b.sock' # comment
        """
        #expect(UnixSocketHTTPClient.parseSocketPathFromTOML(literal) == "~/my-state/b.sock")

        let wrongSection = """
        [providers.linear]
        socket_path = "/should/not/match.sock"
        [server]
        port = 8090
        """
        #expect(UnixSocketHTTPClient.parseSocketPathFromTOML(wrongSection) == nil)
    }

    @Test("F8: detects custom launchd vs Homebrew LaunchAgent to prevent competing daemons")
    func serviceManagerDetection() throws {
        let base = "/private/tmp/bouncer-sm-\(UUID().uuidString.prefix(8))"
        let agentsDir = "\(base)/Library/LaunchAgents"
        try FileManager.default.createDirectory(atPath: agentsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }

        // Neither installed
        let none = ServiceLauncher.detectServiceManager(homeDirectory: base)
        #expect(none == .none)
        #expect(none.supportsHomebrewActions == false)

        // Homebrew LaunchAgent only
        let brewPlist = "\(agentsDir)/sh.brew.bouncer.plist"
        try "<plist/>".write(toFile: brewPlist, atomically: true, encoding: .utf8)
        let brew = ServiceLauncher.detectServiceManager(homeDirectory: base)
        #expect(brew == .homebrew(plistPath: brewPlist))
        #expect(brew.supportsHomebrewActions == true)

        // Custom launchd LaunchAgent present (even alongside Homebrew -> refuse Homebrew control)
        let customPlist = "\(agentsDir)/xyz.databeets.bouncer.plist"
        try "<plist/>".write(toFile: customPlist, atomically: true, encoding: .utf8)
        let customWithBrew = ServiceLauncher.detectServiceManager(homeDirectory: base)
        #expect(customWithBrew == .customLaunchAgent(plistPath: customPlist))
        #expect(customWithBrew.supportsHomebrewActions == false)

        // Custom launchd LaunchAgent alone
        try FileManager.default.removeItem(atPath: brewPlist)
        let customOnly = ServiceLauncher.detectServiceManager(homeDirectory: base)
        #expect(customOnly == .customLaunchAgent(plistPath: customPlist))
        #expect(customOnly.supportsHomebrewActions == false)
    }

    @Test("T21: transitions to .stale after 2 consecutive failed polls")
    @MainActor
    func staleStateAfterTwoConsecutiveFailedPolls() async throws {
        let shouldFail = LockedFlag(false)
        let server = try MockUnixHTTPServer { _ in
            if shouldFail.value {
                return MockUnixHTTPServer.jsonResponse(
                    status: 503,
                    reason: "Service Unavailable",
                    json: #"{"error":"overloaded"}"#
                )
            }
            return MockUnixHTTPServer.jsonResponse(
                json: #"{"overall_status":"ok","providers":[],"grants":[],"summary":{}}"#
            )
        }
        defer { server.stop() }

        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 2.0),
            serviceManager: ServiceManagerKind.none
        )
        await model.refresh()
        #expect(model.connectionState == .connected)
        #expect(model.consecutivePollFailures == 0)

        shouldFail.value = true

        // 1st failed poll: not stale yet
        await model.refresh(silent: true)
        #expect(model.consecutivePollFailures == 1)
        #expect(model.connectionState == .connected)

        // 2nd failed poll: transitions to .stale
        await model.refresh(silent: true)
        #expect(model.consecutivePollFailures == 2)
        #expect(model.isStale == true)
        #expect(model.connectionState.pillLabel == "Stale")

        // Recovery clears stale state
        shouldFail.value = false
        await model.refresh(silent: true)
        #expect(model.connectionState == .connected)
        #expect(model.consecutivePollFailures == 0)
    }

    @Test("T21/U3: polls lightweight /health while closed (overview every 3rd poll) and /admin/overview when open")
    @MainActor
    func lightPollingWhilePopoverClosed() async throws {
        // Captured real replies from server a7b16f7 (U3), not hand-written bodies.
        let server = try ReplayUnixServer { req in
            switch req.path {
            case "/health":
                return (try? CapturedReply.raw("needsauth_health")) ?? Data()
            case "/admin/overview":
                return (try? CapturedReply.raw("needsauth_overview")) ?? Data()
            default:
                return ReplayUnixServer.json(#"{"error":"not found"}"#, status: "404 Not Found")
            }
        }
        defer { server.stop() }

        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 2.0),
            homeDirectory: "/private/tmp/bouncer-nonexistent-home",
            serviceManager: ServiceManagerKind.none,
            closedOverviewEvery: 3
        )
        #expect(model.isPopoverOpen == false)

        await model.poll(silent: true)
        await model.poll(silent: true)
        await model.poll(silent: true)
        #expect(server.paths == ["/admin/overview", "/health", "/health"])
        #expect(model.isConnected == true)
        #expect(model.hasCriticalAlert == true)

        model.setPopoverOpen(true)
        await model.poll(silent: true)
        await model.poll(silent: true)
        #expect(server.paths == ["/admin/overview", "/health", "/health", "/admin/overview", "/admin/overview"])
        #expect(model.overview != nil)
        #expect(model.hasCriticalAlert == true)
    }
}
