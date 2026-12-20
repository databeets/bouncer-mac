import Darwin
import Foundation
import Testing

@testable import BouncerMac

/// Contract tests (U3): every reply the app reads is decoded from a reply captured from a real
/// bouncer server (`Fixtures/captured/`, server commit a7b16f7 = v0.1.2, and v0.1.1 for the old
/// `/health` shape), never from a hand-written body.
@Suite("Server contract (captured replies)")
struct ServerContractTests {
    /// Routes each request to the captured reply of the current scenario (`healthy` or `needsauth`).
    static func replayServer(scenario: Locked<String>, set: String) throws -> ReplayUnixServer {
        try ReplayUnixServer { req in
            let name: String
            switch (req.method, req.path) {
            case ("GET", "/health"): name = "health"
            case ("GET", "/admin/overview"): name = "overview"
            case ("PATCH", let p) where p.hasPrefix("/admin/grants/"): name = "patch_grant"
            case ("POST", "/admin/providers/demo2/refresh"): name = "refresh_ok"
            case ("POST", "/admin/providers/demo/refresh"): name = "refresh_error"
            case ("POST", "/admin/ui/login-code"): name = "login_code"
            default:
                return ReplayUnixServer.json(#"{"error":"not found"}"#, status: "404 Not Found")
            }
            return (try? CapturedReply.raw("\(scenario.value)_\(name)", set: set))
                ?? ReplayUnixServer.json(#"{"error":"no fixture"}"#, status: "500 Internal Server Error")
        }
    }

    @Test("U3: v0.1.2 /health decodes ok, version, provider count and audit_ok", arguments: CapturedReply.sets)
    func decodeCurrentHealth(set: String) throws {
        for scenario in ["healthy", "needsauth"] {
            let h = try JSONDecoder().decode(HealthResponse.self, from: CapturedReply.body("\(scenario)_health", set: set))
            #expect(h.ok == true)
            #expect(h.version == "0.1.2")
            // needsauth: 2 providers at a7b16f7; the merged capture adds a third (demo3).
            #expect(h.providerCount == (scenario == "healthy" ? 1 : (set == "captured" ? 2 : 3)))
            #expect(h.auditOk == true)
            #expect(h.carriesProviderDetail == false)
            #expect(h.hasCriticalAlert == false)
            #expect(h.hasAttentionAlert == false)
        }
    }

    @Test("U3: v0.1.1 /health (provider list) still decodes and reports needs-auth")
    func decodeLegacyHealth() throws {
        let h = try JSONDecoder().decode(HealthResponse.self, from: CapturedReply.body("v011_health"))
        #expect(h.version == "0.1.1")
        #expect(h.carriesProviderDetail == true)
        #expect(h.providerCount == 1)
        #expect(h.providers.first?.provider == "demo")
        #expect(h.hasCriticalAlert == true)
    }

    @Test("U3: /health with ok=false or audit_ok=false asks for attention; unknown keys ignored")
    func healthNotOk() throws {
        let h = try JSONDecoder().decode(
            HealthResponse.self,
            from: Data(#"{"ok":false,"version":"9.9","providers":3,"audit_ok":false,"future":{"x":[1]}}"#.utf8)
        )
        #expect(h.providerCount == 3)
        #expect(h.hasAttentionAlert == true)
        #expect(h.hasCriticalAlert == false)
    }

    @Test("U3: every captured reply the app uses decodes through BouncerAPI over a socket", arguments: CapturedReply.sets)
    func everyCapturedReplyDecodes(set: String) async throws {
        let scenario = Locked("needsauth")
        let server = try Self.replayServer(scenario: scenario, set: set)
        defer { server.stop() }
        let api = BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 3)

        let health = try await api.fetchHealth()
        #expect(health.ok == true && (health.providerCount ?? 0) >= 2)

        let overview = try await api.fetchOverview()
        #expect(overview.overallStatus == "needs_auth")
        let providers = Dictionary(uniqueKeysWithValues: overview.providers.map { ($0.provider, $0) })
        #expect(providers["demo"]?.needsAuth == true)
        #expect(providers["demo"]?.isCriticalAlert == true)
        #expect(providers["demo2"]?.isCriticalAlert == false)
        #expect(overview.hasCriticalAlert == true)
        #expect(overview.summary.total >= 3)
        let byName = Dictionary(uniqueKeysWithValues: overview.grants.map { ($0.displayName, $0) })
        #expect(byName["plain-shadow"]?.effectiveMode == .shadow)
        #expect(byName["ro-catchall-live"]?.effectiveMode == .live)
        #expect(byName["ro-with-live-rule"]?.effectiveMode?.rawValue == "readonly (+live rules)")

        let patched = try await api.updateGrantMode(grantID: byName["ro-with-live-rule"]!.grantId, mode: .shadow)
        #expect(patched.mode == .shadow)
        #expect(patched.effectiveMode?.rawValue == "shadow (+live rules)")

        let refreshed = try await api.refreshProvider(name: "demo2", owner: "local")
        #expect(refreshed.refreshed == true)
        #expect(refreshed.provider == "demo2")
        #expect(refreshed.refreshCount == 1)

        do {
            _ = try await api.refreshProvider(name: "demo")
            Issue.record("refresh of a provider without credentials must fail")
        } catch let error as BouncerAPIError {
            #expect(error == .httpError(statusCode: 401, message: "No credentials configured for 'demo'."))
        }

        let login = try await api.mintUILoginCode()
        #expect(login.expiresInSeconds == 60)
        #expect(validateLoginURL(login.loginUrl) != nil)
    }

    @Test(
        "U3: healthy server — popover closed stays connected with no alert across health and overview polls",
        arguments: CapturedReply.sets
    )
    @MainActor
    func closedPopoverHealthyStaysConnected(set: String) async throws {
        let scenario = Locked("healthy")
        let server = try Self.replayServer(scenario: scenario, set: set)
        defer { server.stop() }
        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 3),
            homeDirectory: "/private/tmp/bouncer-nonexistent-home",
            serviceManager: ServiceManagerKind.none,
            closedOverviewEvery: 3,
            openURLHandler: { _ in Issue.record("must not open"); return false }
        )
        for _ in 0..<4 {
            await model.poll(silent: true)
            #expect(model.connectionState == .connected)
            #expect(model.consecutivePollFailures == 0)
            #expect(model.hasAttentionAlert == false)
            #expect(model.hasCriticalAlert == false)
        }
        #expect(server.paths == ["/admin/overview", "/health", "/health", "/admin/overview"])
    }

    @Test("U3: popover closed — a provider that needs sign-in turns the badge critical and keeps it", arguments: CapturedReply.sets)
    @MainActor
    func closedPopoverNeedsAuthTurnsCritical(set: String) async throws {
        let scenario = Locked("healthy")
        let server = try Self.replayServer(scenario: scenario, set: set)
        defer { server.stop() }
        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 3),
            homeDirectory: "/private/tmp/bouncer-nonexistent-home",
            serviceManager: ServiceManagerKind.none,
            closedOverviewEvery: 3,
            openURLHandler: { _ in Issue.record("must not open"); return false }
        )
        await model.poll(silent: true)  // overview (healthy)
        #expect(model.hasCriticalAlert == false)

        scenario.value = "needsauth"
        // Within one overview period the critical state must appear, and later /health polls keep it.
        var sawCritical = false
        for _ in 0..<6 {
            await model.poll(silent: true)
            #expect(model.connectionState == .connected)
            if model.hasCriticalAlert { sawCritical = true }
            if sawCritical { #expect(model.hasCriticalAlert == true) }
        }
        #expect(sawCritical)
        #expect(model.isStale == false)
        #expect(server.paths.filter { $0 == "/health" }.count == 4)

        // Recovery: back to healthy clears the critical badge at the next overview poll.
        scenario.value = "healthy"
        for _ in 0..<3 { await model.poll(silent: true) }
        #expect(model.hasCriticalAlert == false)
        #expect(model.connectionState == .connected)
    }

    @Test("U3: against a v0.1.1 server the closed popover still reads needs-auth from /health", arguments: CapturedReply.sets)
    @MainActor
    func closedPopoverLegacyHealth(set: String) async throws {
        let server = try ReplayUnixServer { req in
            if req.path == "/health" { return (try? CapturedReply.raw("v011_health")) ?? Data() }
            return (try? CapturedReply.raw("healthy_overview", set: set)) ?? Data()
        }
        defer { server.stop() }
        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 3),
            homeDirectory: "/private/tmp/bouncer-nonexistent-home",
            serviceManager: ServiceManagerKind.none,
            closedOverviewEvery: 3,
            openURLHandler: { _ in false }
        )
        await model.poll(silent: true)  // overview: healthy
        #expect(model.hasCriticalAlert == false)
        await model.poll(silent: true)  // old /health lists a provider that needs auth
        #expect(model.connectionState == .connected)
        #expect(model.hasCriticalAlert == true)
    }

    @Test("U3 (8afac9c): an overview whose audit tail holds a summary entry decodes; the model stays connected")
    @MainActor
    func overviewWithAuditSummary() async throws {
        let body = try CapturedReply.body("summary_overview", set: "captured-r4")
        let raw = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let audit = try #require(raw["audit"] as? [[String: Any]])
        #expect(audit.contains { $0["decision"] as? String == "summary" }, "fixture must hold a summary entry")
        let stats = try #require(raw["audit_stats"] as? [String: Any])
        #expect(stats["healthy"] as? Bool == true)

        let overview = try JSONDecoder().decode(OverviewResponse.self, from: body)
        // The flooding grant was not persistent, so after the restart only the audit tail remembers it.
        #expect(overview.providers.map(\.provider) == ["demo2"])
        #expect(overview.summary.denied >= 1)

        let server = try ReplayUnixServer { req in
            (try? CapturedReply.raw(req.path == "/health" ? "summary_health" : "summary_overview", set: "captured-r4")) ?? Data()
        }
        defer { server.stop() }
        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 3),
            homeDirectory: "/private/tmp/bouncer-nonexistent-home",
            serviceManager: ServiceManagerKind.none,
            openURLHandler: { _ in false }
        )
        for _ in 0..<3 { await model.poll(silent: true) }
        #expect(model.connectionState == .connected)
        model.setPopoverOpen(true)
        await model.poll(silent: true)
        #expect(model.overview?.providers.count == 1)
        #expect(model.connectionState == .connected)
    }

    @Test("U3: the merged server's replies carry nosniff and still parse", arguments: ["healthy_health", "needsauth_overview", "needsauth_patch_locked_500"])
    func mergedHeaders(name: String) throws {
        let response = try CapturedReply.response(name, set: "captured-r4")
        #expect(response.header("x-content-type-options") == "nosniff")
        #expect(response.header("content-type")?.hasPrefix("application/json") == true)
    }
}
