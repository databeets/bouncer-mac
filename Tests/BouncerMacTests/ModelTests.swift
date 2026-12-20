import Darwin
import Foundation
import Testing

@testable import BouncerMac

private let scratchHome = "/private/tmp/bouncer-nonexistent-home"

@Suite("App model (U15)", .serialized)
struct ModelTests {
    /// Server whose overview is slow and reports the mode as it was when the request arrived,
    /// like a server that serialised the overview before a concurrent PATCH landed.
    private static func racingServer(mode: Locked<String>, patchStatus: String = "200 OK") throws -> ReplayUnixServer {
        try ReplayUnixServer { req in
            if req.method == "PATCH" {
                if patchStatus != "200 OK" {
                    return ReplayUnixServer.json(#"{"error":"grant is locked"}"#, status: patchStatus)
                }
                let body = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: String]
                let newMode = body?["mode"] ?? "?"
                mode.value = newMode
                return ReplayUnixServer.json(
                    #"{"grant_id":"g1","name":"agent","mode":"\#(newMode)","effective_mode":"\#(newMode) (+live rules)"}"#
                )
            }
            let snapshot = mode.value
            usleep(500_000)
            return ReplayUnixServer.json(
                #"{"providers":[],"grants":[{"grant_id":"g1","name":"agent","mode":"\#(snapshot)","effective_mode":"\#(snapshot)"}]}"#
            )
        }
    }

    @Test("U15: a successful mode change is not undone by an older overview poll in flight")
    @MainActor
    func patchNotUndoneByOlderPoll() async throws {
        let mode = Locked("readonly")
        let server = try Self.racingServer(mode: mode)
        defer { server.stop() }
        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 3),
            homeDirectory: scratchHome,
            serviceManager: ServiceManagerKind.none,
            openURLHandler: { _ in false }
        )
        await model.refresh()
        let grant = try #require(model.overview?.grants.first)
        #expect(grant.mode == .readonly)

        async let slowPoll: Void = model.refresh(silent: true)
        try await Task.sleep(for: .milliseconds(150))
        await model.updateGrantMode(grant: grant, to: .shadow)
        await slowPoll

        #expect(mode.value == "shadow")
        let shown = try #require(model.overview?.grants.first)
        #expect(shown.mode == .shadow, "the older poll undid the change on screen")
        // The grant the server returned is what is shown, effective mode included.
        #expect(shown.effectiveMode?.rawValue == "shadow (+live rules)")

        // A poll that starts after the change is authoritative again.
        await model.refresh(silent: true)
        #expect(model.overview?.grants.first?.mode == .shadow)
        #expect(model.overview?.grants.first?.effectiveMode == .shadow)
    }

    @Test("U15: a failed mode change restores only that grant and shows the error")
    @MainActor
    func failedPatchRestoresGrant() async throws {
        let mode = Locked("readonly")
        let server = try Self.racingServer(mode: mode, patchStatus: "409 Conflict")
        defer { server.stop() }
        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 3),
            homeDirectory: scratchHome,
            serviceManager: ServiceManagerKind.none,
            openURLHandler: { _ in false }
        )
        await model.refresh()
        let grant = try #require(model.overview?.grants.first)
        await model.updateGrantMode(grant: grant, to: .shadow)
        #expect(model.overview?.grants.first?.mode == .readonly)
        #expect(model.errorBanner?.contains("grant is locked") == true)
    }
}

@Suite("Confirmations (section 6)", .serialized)
struct ConfirmationTests {
    /// A healthy server (captured replies) that also accepts PATCH and records the requests.
    private static func server() throws -> ReplayUnixServer {
        try ReplayUnixServer { req in
            switch (req.method, req.path) {
            case ("GET", "/admin/overview"): return (try? CapturedReply.raw("healthy_overview")) ?? Data()
            case ("GET", "/health"): return (try? CapturedReply.raw("healthy_health")) ?? Data()
            case ("PATCH", _): return (try? CapturedReply.raw("healthy_patch_grant")) ?? Data()
            default: return ReplayUnixServer.json(#"{"error":"not found"}"#, status: "404 Not Found")
            }
        }
    }

    /// A scratch home whose LaunchAgents folder holds the given plist names.
    private static func home(agents: [String]) throws -> ScratchDir {
        let dir = try ScratchDir("bnhm")
        let la = "\(dir.path)/Library/LaunchAgents"
        try FileManager.default.createDirectory(atPath: la, withIntermediateDirectories: true)
        for name in agents {
            try "<plist/>".write(toFile: "\(la)/\(name)", atomically: true, encoding: .utf8)
        }
        return dir
    }

    @MainActor
    private static func model(
        socket: String,
        home: String,
        calls: Locked<[ServiceAction]>
    ) -> BouncerAppModel {
        BouncerAppModel(
            api: BouncerAPI(socketPath: socket, timeoutSeconds: 3),
            homeDirectory: home,
            serviceRunner: { action, _ in
                calls.mutate { $0.append(action) }
                return ServiceProcessResult(exitCode: 0, output: "")
            },
            openURLHandler: { _ in false }
        )
    }

    @Test("Section 6: switching a grant to Live sends nothing until the owner confirms")
    @MainActor
    func liveNeedsConfirmation() async throws {
        let server = try Self.server()
        defer { server.stop() }
        let home = try Self.home(agents: [])
        defer { home.remove() }
        let model = Self.model(socket: server.socketPath, home: home.path, calls: Locked([]))
        await model.refresh()
        let grant = try #require(model.overview?.grants.first { $0.displayName == "plain-shadow" })
        let other = try #require(model.overview?.grants.first { $0.displayName == "ro-with-live-rule" })
        let patches = { server.requests.filter { $0.method == "PATCH" } }

        await model.updateGrantMode(grant: grant, to: .live)
        #expect(model.pendingLiveGrantID == grant.grantId)
        #expect(patches().isEmpty, "a Live switch was sent without confirmation")

        // Confirming another grant, or cancelling, sends nothing.
        await model.confirmLive(for: other)
        model.cancelLiveConfirmation()
        await model.confirmLive(for: grant)
        #expect(patches().isEmpty)

        // Closing the popover drops a pending confirmation.
        await model.updateGrantMode(grant: grant, to: .live)
        model.setPopoverOpen(false)
        #expect(model.pendingLiveGrantID == nil)
        await model.confirmLive(for: grant)
        #expect(patches().isEmpty)

        // Ask, then confirm: exactly one PATCH with mode live.
        await model.updateGrantMode(grant: grant, to: .live)
        await model.confirmLive(for: grant)
        #expect(model.pendingLiveGrantID == nil)
        let sent = patches()
        #expect(sent.count == 1)
        #expect(sent.first?.path == "/admin/grants/\(grant.grantId)")
        let body = try JSONDecoder().decode([String: String].self, from: sent.first?.body ?? Data())
        #expect(body["mode"] == "live")

        // A non-Live change is sent at once.
        await model.updateGrantMode(grant: other, to: .shadow)
        #expect(patches().count == 2)
    }

    @Test("Section 6: restart runs only after confirmation; start runs at once when offline")
    @MainActor
    func restartNeedsConfirmation() async throws {
        let server = try Self.server()
        defer { server.stop() }
        let home = try Self.home(agents: ["sh.brew.bouncer.plist"])
        defer { home.remove() }
        let calls = Locked<[ServiceAction]>([])
        let model = Self.model(socket: server.socketPath, home: home.path, calls: calls)
        await model.refresh()
        #expect(model.isConnected)
        #expect(model.supportsHomebrewServiceControl)

        await model.requestServiceAction()
        #expect(model.confirmingRestart == true)
        #expect(calls.value.isEmpty, "restart ran without confirmation")
        await model.manageBrewService(.restart)
        #expect(calls.value.isEmpty, "restart ran without confirmation")

        model.cancelRestart()
        await model.confirmRestart()
        #expect(calls.value.isEmpty)

        await model.requestServiceAction()
        await model.confirmRestart()
        #expect(calls.value == [.restart])
        #expect(model.confirmingRestart == false)

        // Offline: the same button starts the service directly.
        let offline = Self.model(socket: "/private/tmp/bnoff-\(UUID().uuidString.prefix(8))/b.sock", home: home.path, calls: calls)
        await offline.refresh()
        #expect(offline.isConnected == false)
        await offline.requestServiceAction()
        #expect(calls.value == [.restart, .start])
    }

    @Test("Section 6: no Homebrew command runs when another launch agent manages bouncer")
    @MainActor
    func noBrewUnderOtherLaunchAgent() async throws {
        let home = try Self.home(agents: ["sh.brew.bouncer.plist", "xyz.databeets.bouncer.plist"])
        defer { home.remove() }
        let calls = Locked<[ServiceAction]>([])
        let model = Self.model(socket: "/private/tmp/bnoff-\(UUID().uuidString.prefix(8))/b.sock", home: home.path, calls: calls)
        await model.refresh()
        await model.requestServiceAction()
        await model.manageBrewService(.start)
        await model.manageBrewService(.restart)
        await model.confirmRestart()
        #expect(calls.value.isEmpty)
        #expect(model.errorBanner?.contains("refusing to run Homebrew services") == true)
    }
}

@Suite("Single instance (G6)")
struct SingleInstanceTests {
    @Test("G6: a second copy quits; of two racing copies exactly one stays")
    func secondCopyQuits() {
        typealias I = SingleInstanceGuard.Instance
        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = Date(timeIntervalSince1970: 1_005)
        let first = I(pid: 100, launchDate: t0)
        let second = I(pid: 200, launchDate: t1)
        #expect(SingleInstanceGuard.shouldQuit(own: second, others: [first]) == true)
        #expect(SingleInstanceGuard.shouldQuit(own: first, others: [second]) == false)
        #expect(SingleInstanceGuard.shouldQuit(own: first, others: []) == false)
        let a = I(pid: 300, launchDate: t0)
        let b = I(pid: 301, launchDate: t0)
        #expect(SingleInstanceGuard.shouldQuit(own: a, others: [b]) == false)
        #expect(SingleInstanceGuard.shouldQuit(own: b, others: [a]) == true)
        // Unknown launch time of the other copy: assume it was first.
        #expect(SingleInstanceGuard.shouldQuit(own: first, others: [I(pid: 400, launchDate: nil)]) == true)
    }

    @Test("G6: the bundle's Info.plist prohibits multiple instances")
    func infoPlistProhibitsMultipleInstances() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: repo.appendingPathComponent("Resources/Info.plist"))
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        #expect(plist["LSMultipleInstancesProhibited"] as? Bool == true)
        #expect(plist["CFBundleIdentifier"] as? String == "xyz.databeets.bouncer.mac")
    }
}
