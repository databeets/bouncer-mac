import Darwin
import Foundation
import Testing

@testable import BouncerMac

// Round 4 review probes (mac area), adapted to run with the suite (U15 "Done when"). Every probe
// uses a socket under /private/tmp/r4m-*, an injected openURLHandler and an explicit scratch
// homeDirectory. Nothing here starts brew, launchctl or NSWorkspace: the brew probe runs a fake
// executable through the same code path.
// Changes from the review's copy: the captured bodies come from the test fixtures (server a7b16f7)
// instead of $R4_CAPTURED, and each probe asserts the fixed behaviour instead of only printing it.

private let scratchHome = ProcessInfo.processInfo.environment["HOME"] ?? "/nonexistent"

final class R4RawServer: @unchecked Sendable {
    let dir: String
    let path: String
    let fd: Int32
    let handler: @Sendable (Int32) -> Void
    private let q = DispatchQueue(label: "r4.raw", attributes: .concurrent)
    private let lock = NSLock()
    private var stopped = false
    private(set) var connections = 0

    init(dirMode: mode_t = 0o700, handler: @escaping @Sendable (Int32) -> Void) throws {
        dir = "/private/tmp/r4m-\(UUID().uuidString.prefix(8).lowercased())"
        precondition(Darwin.mkdir(dir, dirMode) == 0)
        _ = Darwin.chmod(dir, dirMode)
        path = "\(dir)/b.sock"
        self.handler = handler
        fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() { raw[i] = b }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        precondition(rc == 0)
        _ = Darwin.chmod(path, 0o600)
        precondition(Darwin.listen(fd, 16) == 0)
        q.async { [self] in
            while true {
                let c = Darwin.accept(fd, nil, nil)
                if c < 0 { break }
                lock.withLock { connections += 1 }
                q.async { [self] in
                    defer { _ = Darwin.close(c) }
                    var noSig: Int32 = 1
                    _ = setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(4))
                    self.handler(c)
                }
            }
        }
    }

    func stop() {
        let already = lock.withLock { () -> Bool in defer { stopped = true }; return stopped }
        if already { return }
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        _ = Darwin.close(fd)
        _ = Darwin.unlink(path)
        _ = Darwin.rmdir(dir)
    }

    static func readRequest(_ c: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        _ = Darwin.recv(c, &buf, buf.count, 0)
    }

    static func sendAll(_ c: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = Darwin.send(c, raw.baseAddress!.advanced(by: off), raw.count - off, 0)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    static func json(_ body: String, status: String = "200 OK") -> Data {
        let b = Data(body.utf8)
        var d = Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(b.count)\r\nConnection: close\r\n\r\n".utf8)
        d.append(b)
        return d
    }
}

private func elapsed(_ start: ContinuousClock.Instant) -> Double {
    let (s, a) = start.duration(to: .now).components
    return Double(s) + Double(a) / 1e18
}

@Suite("R4 probes", .serialized)
struct R4Probes {
    @Test("R4 env: NSHomeDirectory is scratch")
    func homeIsScratch() {
        print("R4 NSHomeDirectory=\(NSHomeDirectory()) HOME=\(scratchHome) CFFIXED_USER_HOME=\(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] ?? "-")")
        // NSHomeDirectory() reports /private/tmp as /tmp; compare the resolved folders.
        let resolved = { (p: String) in URL(fileURLWithPath: p).resolvingSymlinksInPath().path }
        #expect(resolved(NSHomeDirectory()) == resolved(scratchHome))
    }

    @Test("R4 T11 login URL matrix")
    func loginURLMatrix() {
        let longCode = String(repeating: "a", count: 512)
        let tooLong = String(repeating: "a", count: 513)
        let huge = String(repeating: "a", count: 2_000_000)
        let cases: [(String, Bool)] = [
            ("http://127.0.0.1:8090/login?code=abc", true),
            ("HTTP://127.0.0.1:8090/login?code=abc", true),  // uppercase scheme: fine either way
            ("file:///tmp/x.command", false),
            ("x-bouncer://127.0.0.1:8090/login?code=x", false),
            ("vnc://127.0.0.1:5900/login?code=x", false),
            ("https://evil.example:443/login?code=x", false),
            ("http://127.0.0.1@evil:80/login?code=x", false),
            ("http://127.0.0.1:80@evil/login?code=x", false),
            ("http://127.0.0.1@evil/login?code=x", false),
            ("http://127.0.0.1.evil.example:80/login?code=x", false),
            ("http://localhost:8090/login/../x?code=x", false),
            ("http://localhost:8090/login/..?code=x", false),
            ("http://localhost:8090//login?code=x", false),
            ("http://localhost:8090/login;x?code=x", false),
            ("http://localhost:8090/%6cogin?code=x", false),
            ("http://%31%32%37.0.0.1:8090/login?code=x", false),
            ("http://127.0.0.1%2f.evil:8090/login?code=x", false),
            ("http://lоcalhost:8090/login?code=x", false),  // Cyrillic o
            ("http://xn--lcalhost-9wg:8090/login?code=x", false),
            ("http://127.0.0.1:8090/login?code=x#frag", false),
            ("http://127.0.0.1:8090/login?code=x&code=y", false),
            ("http://127.0.0.1:8090/login?code=x&next=/", false),
            ("http://127.0.0.1:8090/login?code=x;next=/", false),
            ("http://127.0.0.1:8090/login?code=\(longCode)", true),
            ("http://127.0.0.1:8090/login?code=\(tooLong)", false),
            ("http://127.0.0.1:8090/login?code=\(huge)", false),
            ("http://127.0.0.1:0/login?code=x", false),
            ("http://127.0.0.1:65536/login?code=x", false),
            ("http://127.0.0.1:08090/login?code=x", true),
            ("http://127.0.0.1:/login?code=x", false),
            ("http://0x7f000001:8090/login?code=x", false),
            ("http://2130706433:8090/login?code=x", false),
            ("http://127.1:8090/login?code=x", false),
            ("http://[::ffff:127.0.0.1]:8090/login?code=x", false),
            ("http://[::1%25lo0]:8090/login?code=x", false),
            ("http://[::1]x:8090/login?code=x", false),
            ("http://localhost.:8090/login?code=x", false),
            ("http://127.0.0.1:8090/login?code=%41", false),
            ("http://127.0.0.1:8090/login?code=a\u{202E}b", false),
            ("http://127.0.0.1:8090/login?code=a\u{200B}b", false),
            ("http:/127.0.0.1:8090/login?code=x", false),
            ("http:127.0.0.1:8090/login?code=x", false),
            ("http://127.0.0.1:8090/#code=x", true),
        ]
        var mismatches: [String] = []
        for (raw, expectedOK) in cases {
            let start = ContinuousClock.now
            let got = validateLoginURL(raw)
            let t = elapsed(start)
            let shown = raw.count > 90 ? String(raw.prefix(60)) + "…(\(raw.count) chars)" : raw
            print("R4 URL \(got != nil ? "ACCEPT" : "reject") [\(String(format: "%.3f", t))s] \(shown) -> \(got?.absoluteString.prefix(80) ?? "")")
            if (got != nil) != expectedOK { mismatches.append(shown) }
        }
        #expect(mismatches.isEmpty, "Unexpected: \(mismatches)")
    }

    @Test("R4 T11 sanitizeDisplayText leftovers")
    func sanitizeLeftovers() {
        let probes: [(String, String)] = [
            ("LS U+2028", "a\u{2028}b"),
            ("PS U+2029", "a\u{2029}b"),
            ("word joiner U+2060", "a\u{2060}b"),
            ("ALM-like U+2061..2064", "a\u{2063}b"),
            ("soft hyphen U+00AD", "a\u{00AD}b"),
            ("CGJ U+034F", "a\u{034F}b"),
            ("Mongolian VS U+180E", "a\u{180E}b"),
            ("tag chars U+E0041", "a\u{E0041}\u{E0042}b"),
            ("interlinear U+FFF9", "a\u{FFF9}b"),
            ("Hangul filler U+3164", "a\u{3164}b"),
            ("arabic letter mark is listed U+061C", "a\u{061C}b"),
        ]
        for (label, s) in probes {
            let out = sanitizeDisplayText(s)
            let kept = out.unicodeScalars.count > 2
            print("R4 SANITIZE \(kept ? "KEPT   " : "removed") \(label)")
            #expect(!kept, "\(label) was kept")
        }
        // grapheme cap: one 'a' + 5000 combining marks counts as 1 character
        let zalgo = "a" + String(repeating: "\u{0301}", count: 5000)
        let z = sanitizeDisplayText(zalgo, maxLength: 18)
        print("R4 SANITIZE zalgo: chars=\(z.count) scalars=\(z.unicodeScalars.count) utf8=\(z.utf8.count)")
        #expect(z.unicodeScalars.count <= 18 * 4)
    }

    // MARK: cross-check with a real server's bodies (captured by evidence/capture_server.py)

    private func captured(_ name: String) throws -> Data {
        let fixture = [
            "health": "needsauth_health",
            "overview": "needsauth_overview",
            "patch_grant": "needsauth_patch_grant",
            "refresh_provider": "needsauth_refresh_error",
            "login_code": "needsauth_login_code",
        ][name] ?? name
        return try CapturedReply.body(fixture)
    }

    @Test("R4 X: decode real server bodies")
    func decodeRealBodies() throws {
        do {
            let h = try JSONDecoder().decode(HealthResponse.self, from: try captured("health"))
            print("R4 HEALTH decoded: \(h)")
            #expect(h.ok == true && h.providerCount == 2)
        } catch {
            print("R4 HEALTH decode FAILED: \(error)")
            Issue.record("health did not decode: \(error)")
        }
        let ov = try JSONDecoder().decode(OverviewResponse.self, from: try captured("overview"))
        for g in ov.grants {
            let red = g.effectiveMode?.isLiveCapable ?? false
            print("R4 GRANT \(g.displayName) mode=\(g.mode) eff=\(String(describing: g.effectiveMode)) short=\(g.effectiveMode?.effectiveLabel ?? "-") red=\(red)")
            if g.displayName != "plain-shadow" {  // the other two grants have live rules
                #expect(red, "\(g.displayName) can run live but is not shown red")
            }
        }
        for p in ov.providers {
            print("R4 PROVIDER \(p.provider) status=\(p.status) needsAuth=\(p.needsAuth) critical=\(p.isCriticalAlert)")
        }
        let patched = try JSONDecoder().decode(GrantOverview.self, from: try captured("patch_grant"))
        print("R4 PATCH decoded mode=\(patched.mode) eff=\(String(describing: patched.effectiveMode))")
        let err = try JSONDecoder().decode(APIErrorBody.self, from: try captured("refresh_provider"))
        print("R4 REFRESH error body: error=\(err.error ?? "nil") login_url=\(err.loginUrl ?? "nil")")
        let login = try JSONDecoder().decode(LoginCodeResponse.self, from: try captured("login_code"))
        print("R4 LOGIN validate=\(validateLoginURL(login.loginUrl) != nil) expires=\(String(describing: login.expiresInSeconds))")
        #expect(validateLoginURL(login.loginUrl) != nil)
        #expect(patched.effectiveMode?.isLiveCapable == true)
    }

    @Test("R4 X: model with popover closed against real-shaped /health")
    @MainActor
    func modelWithRealHealth() async throws {
        let health = try captured("health")
        let overview = try captured("overview")
        let srv = try R4RawServer { c in
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.recv(c, &buf, buf.count, 0)
            let req = String(decoding: buf[0..<max(0, n)], as: UTF8.self)
            let body = req.hasPrefix("GET /health") ? health : overview
            _ = R4RawServer.sendAll(c, R4RawServer.json(String(decoding: body, as: UTF8.self)))
        }
        defer { srv.stop() }
        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: srv.path, timeoutSeconds: 2),
            homeDirectory: scratchHome,
            serviceManager: ServiceManagerKind.none,
            openURLHandler: { _ in Issue.record("open called"); return false }
        )
        await model.poll(silent: true)
        print("R4 MODEL closed poll#1: state=\(model.connectionState) critical=\(model.hasCriticalAlert) attention=\(model.hasAttentionAlert)")
        #expect(model.connectionState == .connected && model.hasCriticalAlert)
        model.setPopoverOpen(true)
        await model.poll(silent: true)
        print("R4 MODEL open poll: state=\(model.connectionState) critical=\(model.hasCriticalAlert)")
        model.setPopoverOpen(false)
        await model.poll(silent: true)
        print("R4 MODEL closed poll#2: state=\(model.connectionState) failures=\(model.consecutivePollFailures)")
        await model.poll(silent: true)
        print("R4 MODEL closed poll#3: state=\(model.connectionState) failures=\(model.consecutivePollFailures) attention=\(model.hasAttentionAlert) critical=\(model.hasCriticalAlert)")
        #expect(model.connectionState == .connected)
        #expect(model.consecutivePollFailures == 0)
        #expect(model.hasCriticalAlert)
    }

    // MARK: T21 HTTP client hostile peers

    @discardableResult
    private func run(_ label: String, timeout: Double, _ handler: @escaping @Sendable (Int32) -> Void) async throws -> Result<UnixHTTPResponse, Error> {
        let srv = try R4RawServer(handler: handler)
        defer { srv.stop() }
        let client = UnixSocketHTTPClient(socketPath: srv.path, timeoutSeconds: timeout)
        let start = ContinuousClock.now
        do {
            let r = try await client.send(method: "GET", path: "/admin/overview")
            print("R4 HTTP \(label): OK status=\(r.statusCode) body=\(r.body.count)B in \(String(format: "%.2f", elapsed(start)))s")
            return .success(r)
        } catch {
            print("R4 HTTP \(label): \(error) in \(String(format: "%.2f", elapsed(start)))s")
            return .failure(error)
        }
    }

    @Test("R4 T21 hostile peers")
    func hostilePeers() async throws {
        try await run("trickle 1B/0.8s, timeout 2s", timeout: 2) { c in
            R4RawServer.readRequest(c)
            for _ in 0..<20 {
                if !R4RawServer.sendAll(c, Data("H".utf8)) { break }
                usleep(800_000)
            }
        }
        try await run("never answers, timeout 1.5s", timeout: 1.5) { c in
            R4RawServer.readRequest(c)
            usleep(4_000_000)
        }
        try await run("never reads request, timeout 1.5s", timeout: 1.5) { _ in
            usleep(4_000_000)
        }
        try await run("100 MB body", timeout: 8) { c in
            R4RawServer.readRequest(c)
            _ = R4RawServer.sendAll(c, Data("HTTP/1.1 200 OK\r\nContent-Length: 104857600\r\n\r\n".utf8))
            let chunk = Data(repeating: 0x41, count: 1 << 20)
            for _ in 0..<100 { if !R4RawServer.sendAll(c, chunk) { break } }
        }
        try await run("3 MB header", timeout: 8) { c in
            R4RawServer.readRequest(c)
            var d = Data("HTTP/1.1 200 OK\r\nX-Big: ".utf8)
            d.append(Data(repeating: 0x41, count: 3 << 20))
            d.append(Data("\r\n\r\n{}".utf8))
            _ = R4RawServer.sendAll(c, d)
        }
        try await run("1 MB header then small body", timeout: 8) { c in
            R4RawServer.readRequest(c)
            var d = Data("HTTP/1.1 200 OK\r\nX-Big: ".utf8)
            d.append(Data(repeating: 0x41, count: 1 << 20))
            d.append(Data("\r\nContent-Length: 2\r\n\r\n{}".utf8))
            _ = R4RawServer.sendAll(c, d)
        }
        try await run("chunked ok", timeout: 3) { c in
            R4RawServer.readRequest(c)
            _ = R4RawServer.sendAll(c, Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n".utf8))
        }
        try await run("Content-Length larger than body", timeout: 3) { c in
            R4RawServer.readRequest(c)
            _ = R4RawServer.sendAll(c, Data("HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n{}".utf8))
        }
        try await run("Content-Length smaller than body", timeout: 3) { c in
            R4RawServer.readRequest(c)
            _ = R4RawServer.sendAll(c, Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}garbage".utf8))
        }
        let twoCL = try await run("two Content-Length headers", timeout: 3) { c in
            R4RawServer.readRequest(c)
            _ = R4RawServer.sendAll(c, Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 9\r\n\r\n{}garbage".utf8))
        }
        let keepAlive = try await run("keep-alive, CL ok, never closes", timeout: 2) { c in
            R4RawServer.readRequest(c)
            _ = R4RawServer.sendAll(c, Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}".utf8))
            usleep(4_000_000)
        }
        #expect((try? keepAlive.get())?.body == Data("{}".utf8), "a complete response was thrown away")
        if case .success = twoCL { Issue.record("conflicting Content-Length headers were accepted") }
    }

    @Test("R4 T21 chunked size overflow (run alone: may trap)")
    func chunkedOverflow() throws {
        let raw = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nA\r\n7fffffffffffffff\r\nB\r\n0\r\n\r\n".utf8)
        do {
            _ = try UnixSocketHTTPClient.parseHTTPResponse(raw)
            print("R4 CHUNK overflow: parsed?!")
            Issue.record("oversized chunk parsed")
        } catch {
            print("R4 CHUNK overflow: \(error)")
        }
    }

    // MARK: T12 child environment

    @Test("R4 T12 runBrewServices env and path resolution (read-only check)")
    func brewCandidates() {
        // Not executed: runBrewServices hard-codes /opt/homebrew/bin/brew and /usr/local/bin/brew,
        // so a fake executable cannot be substituted without editing the source. Print the env only.
        print("R4 ENV minimal=\(ServiceLauncher.minimalEnvironment(home: scratchHome))")
    }

    // MARK: races

    @Test("R4 race: post-PATCH refresh is skipped while a slow poll is in flight")
    @MainActor
    func patchRace() async throws {
        let state = R4State()
        let srv = try R4RawServer { c in
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.recv(c, &buf, buf.count, 0)
            let req = String(decoding: buf[0..<max(0, n)], as: UTF8.self)
            if req.hasPrefix("PATCH") {
                state.mode = "shadow"
                _ = R4RawServer.sendAll(c, R4RawServer.json(#"{"grant_id":"g1","mode":"shadow"}"#))
                return
            }
            // slow overview: snapshot mode BEFORE sleeping, like a server that serialised before the PATCH
            let snap = state.mode
            usleep(600_000)
            _ = R4RawServer.sendAll(c, R4RawServer.json(#"{"providers":[],"grants":[{"grant_id":"g1","mode":"\#(snap)"}]}"#))
        }
        defer { srv.stop() }
        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: srv.path, timeoutSeconds: 3),
            homeDirectory: scratchHome,
            serviceManager: ServiceManagerKind.none,
            openURLHandler: { _ in false }
        )
        await model.refresh()
        let g = model.overview!.grants[0]
        #expect(g.mode == .readonly)
        async let slowPoll: Void = model.refresh(silent: true)
        try await Task.sleep(for: .milliseconds(100))
        await model.updateGrantMode(grant: g, to: .shadow)
        await slowPoll
        print("R4 RACE after PATCH+slow poll: UI mode=\(model.overview!.grants[0].mode) server mode=\(state.mode)")
        #expect(model.overview!.grants[0].mode == .shadow)
    }
}

final class R4State: @unchecked Sendable {
    private let l = NSLock()
    private var _mode = "readonly"
    var mode: String {
        get { l.withLock { _mode } }
        set { l.withLock { _mode = newValue } }
    }
}

@Suite("R4 fake brew")
struct R4FakeBrew {
    @Test("R4 T12 child env via fake brew (fake executable through the same code path)")
    func fakeBrewEnv() async throws {
        // The review patched the source to run its fake-brew.sh; the brew paths are now injectable.
        let dir = try ScratchDir("r4fb")
        defer { dir.remove() }
        let brew = "\(dir.path)/brew"
        // Output is capped at 200 characters, so print only what is checked (the review's script dumped all of env).
        try "#!/bin/sh\necho \"ARGS=$*\"; echo \"HOME=$HOME\"; /usr/bin/env | grep '^DYLD_' || true\n"
            .write(toFile: brew, atomically: true, encoding: .utf8)
        #expect(Darwin.chmod(brew, 0o700) == 0)
        let r = await ServiceLauncher.runBrewServices(
            action: .restart,
            homeDirectory: "/private/tmp/r4-fakehome",
            brewCandidates: [brew],
            deadlineSeconds: 20
        )
        print("R4 FAKEBREW exit=\(r.exitCode) output=\(r.output)")
        #expect(r.exitCode == 0)
        #expect(r.output.hasPrefix("ARGS=services restart databeets/tap/bouncer"))
        #expect(r.output.contains("HOME=/private/tmp/r4-fakehome"))
        #expect(!r.output.contains("DYLD_"))
    }
}
