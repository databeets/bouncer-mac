import Foundation
import Testing

@testable import BouncerMac

/// Optional check against a real `bouncer serve` started on a scratch socket (with its
/// `bouncer.sock.lock` beside it). Runs only when `BOUNCER_CONTRACT_SOCKET` names that socket; it is
/// reported as skipped otherwise. Refuses the default socket location so it can never reach a
/// personal instance.
private let contractSocket = ProcessInfo.processInfo.environment["BOUNCER_CONTRACT_SOCKET"] ?? ""

@Suite("Real scratch server (opt-in)")
struct LiveScratchServerTests {
    @Test(
        "U3: the app's client reads a real server's socket, lock file beside it, and the model shows connected",
        .enabled(if: !contractSocket.isEmpty, "set BOUNCER_CONTRACT_SOCKET to a scratch server's socket")
    )
    @MainActor
    func realServer() async throws {
        #expect(!contractSocket.contains("/.local/state/"), "refusing a default-location socket")
        try #require(!contractSocket.contains("/.local/state/"))
        #expect(FileManager.default.fileExists(atPath: contractSocket + ".lock"))
        let api = BouncerAPI(socketPath: contractSocket, timeoutSeconds: 5)
        let health = try await api.fetchHealth()
        #expect(health.ok == true)
        let overview = try await api.fetchOverview()
        #expect(!overview.providers.isEmpty)
        let model = BouncerAppModel(
            api: api,
            homeDirectory: "/private/tmp/bouncer-nonexistent-home",
            serviceManager: ServiceManagerKind.none,
            openURLHandler: { _ in false }
        )
        for _ in 0..<3 { await model.poll(silent: true) }
        #expect(model.connectionState == .connected)
        #expect(model.hasCriticalAlert == overview.hasCriticalAlert)
    }
}
