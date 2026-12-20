import AppKit
import Foundation
import SwiftUI

enum ConnectionState: Equatable, Sendable {
    case connecting
    case connected
    case stale(String)
    case offline(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isStale: Bool {
        if case .stale = self { return true }
        return false
    }

    var hasDisplayableData: Bool {
        switch self {
        case .connected, .stale:
            return true
        case .connecting, .offline:
            return false
        }
    }

    var pillLabel: String {
        switch self {
        case .connecting: return "Connecting"
        case .connected: return "Connected"
        case .stale: return "Stale"
        case .offline: return "Offline"
        }
    }
}

enum AlertLevel: Int, Equatable, Comparable, Sendable {
    case none = 0
    case attention = 1
    case critical = 2

    static func < (lhs: AlertLevel, rhs: AlertLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    static func from(critical: Bool, attention: Bool) -> AlertLevel {
        if critical { return .critical }
        if attention { return .attention }
        return .none
    }
}

@MainActor
@Observable
final class BouncerAppModel {
    static let shared = BouncerAppModel()

    let api: BouncerAPI
    private let homeDirectory: String
    private let openURLHandler: @MainActor (URL) -> Bool

    private(set) var overview: OverviewResponse?
    private(set) var health: HealthResponse?
    private(set) var connectionState: ConnectionState = .connecting
    private(set) var consecutivePollFailures = 0
    private(set) var alertLevel: AlertLevel = .none
    private(set) var isPopoverOpen = false
    private(set) var serviceManager: ServiceManagerKind
    private(set) var isRefreshing = false
    private(set) var refreshingProviders: Set<String> = []
    private(set) var updatingGrants: Set<String> = []
    private(set) var isOpeningWebUI = false
    private(set) var isManagingService = false
    private(set) var statusBanner: String?
    private(set) var errorBanner: String?
    /// Grant waiting for the owner to confirm a switch to Live; no PATCH is sent before that.
    private(set) var pendingLiveGrantID: String?
    /// True while the restart confirmation is shown; no restart runs before the owner confirms.
    private(set) var confirmingRestart = false

    typealias ServiceRunner = @Sendable (ServiceAction, String) async -> ServiceProcessResult
    private let serviceRunner: ServiceRunner

    private var pollTask: Task<Void, Never>?
    private var pollInFlight = false

    /// With the popover closed, every `closedOverviewEvery`-th poll (starting with the first) fetches the
    /// full `/admin/overview` over the socket; the others fetch the minimal `/health` (U3). The v0.1.2
    /// `/health` reply names no provider, so the overview is what keeps the needs-sign-in badge working.
    let closedOverviewEvery: Int
    private var closedPollCount = 0
    /// Alert level taken from the most recent overview; kept while the popover is closed.
    private var overviewAlertLevel: AlertLevel = .none

    init(
        api: BouncerAPI = BouncerAPI(),
        homeDirectory: String = NSHomeDirectory(),
        serviceManager: ServiceManagerKind? = nil,
        closedOverviewEvery: Int = 3,
        serviceRunner: ServiceRunner? = nil,
        openURLHandler: (@MainActor (URL) -> Bool)? = nil
    ) {
        self.serviceRunner = serviceRunner ?? { action, home in
            await ServiceLauncher.runBrewServices(action: action, homeDirectory: home)
        }
        self.api = api
        self.homeDirectory = homeDirectory
        self.closedOverviewEvery = max(1, closedOverviewEvery)
        self.serviceManager = serviceManager ?? ServiceLauncher.detectServiceManager(homeDirectory: homeDirectory)
        self.openURLHandler = openURLHandler ?? { NSWorkspace.shared.open($0) }
    }

    var socketPath: String {
        api.socketPath
    }

    var isConnected: Bool {
        connectionState.isConnected
    }

    var isStale: Bool {
        connectionState.isStale
    }

    var activeGrants: [GrantOverview] {
        overview?.activeGrants ?? []
    }

    var providers: [ProviderOverview] {
        overview?.providers ?? []
    }

    var hasAttentionAlert: Bool {
        if isStale { return true }
        guard isConnected else { return false }
        return alertLevel == .attention || alertLevel == .critical
    }

    var hasCriticalAlert: Bool {
        guard isConnected else { return false }
        return alertLevel == .critical
    }

    var supportsHomebrewServiceControl: Bool {
        serviceManager.supportsHomebrewActions
    }

    func setPopoverOpen(_ open: Bool) {
        isPopoverOpen = open
        if open {
            serviceManager = ServiceLauncher.detectServiceManager(homeDirectory: homeDirectory)
        } else {
            pendingLiveGrantID = nil
            confirmingRestart = false
        }
    }

    func startMonitoring() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.poll(silent: true)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                if Task.isCancelled { break }
                await self.poll(silent: true)
            }
        }
    }

    func stopMonitoring() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Full overview while the popover is open (`GET /admin/overview`). While it is closed, a lightweight
    /// `GET /health` most of the time and the full overview on every `closedOverviewEvery`-th poll (U3),
    /// so the closed menu-bar icon still learns that a provider needs sign-in.
    func poll(silent: Bool = true) async {
        if isPopoverOpen {
            await refresh(silent: silent)
            return
        }
        let overviewDue = closedPollCount % closedOverviewEvery == 0
        closedPollCount &+= 1
        if overviewDue {
            await refresh(silent: silent)
        } else {
            await refreshHealth(silent: silent)
        }
    }

    func refreshHealth(silent: Bool = true) async {
        if silent && pollInFlight { return }
        pollInFlight = true
        defer { pollInFlight = false }

        do {
            let fetched = try await api.fetchHealth()
            health = fetched
            consecutivePollFailures = 0
            connectionState = .connected
            let healthLevel = AlertLevel.from(
                critical: fetched.hasCriticalAlert,
                attention: fetched.hasAttentionAlert
            )
            if fetched.carriesProviderDetail {
                // Old (v0.1.1) reply: it lists providers, so it can set the level on its own.
                alertLevel = healthLevel
            } else {
                // v0.1.2 reply: no provider detail; keep what the last overview said.
                alertLevel = max(overviewAlertLevel, healthLevel)
            }
            if !silent {
                errorBanner = nil
            }
        } catch {
            handlePollFailure(error, silent: silent)
        }
    }

    func refresh(silent: Bool = false) async {
        if silent && pollInFlight { return }
        pollInFlight = true
        if !silent {
            isRefreshing = true
        }
        defer {
            pollInFlight = false
            if !silent {
                isRefreshing = false
            }
        }

        let startGeneration = grantMutationGeneration
        do {
            let fetched = applyingGrantOverrides(
                to: try await api.fetchOverview(),
                startGeneration: startGeneration
            )
            overview = fetched
            consecutivePollFailures = 0
            connectionState = .connected
            overviewAlertLevel = AlertLevel.from(
                critical: fetched.hasCriticalAlert,
                attention: fetched.hasAttentionAlert
            )
            alertLevel = overviewAlertLevel
            if !silent {
                errorBanner = nil
            }
        } catch {
            handlePollFailure(error, silent: silent)
        }
    }

    private func handlePollFailure(_ error: Error, silent: Bool) {
        consecutivePollFailures += 1
        let sanitizedError = sanitizeDisplayText(error.localizedDescription, maxLength: 160)

        if let socketError = error as? UnixSocketHTTPError {
            if socketError.isOffline {
                overview = nil
                health = nil
                overviewAlertLevel = .none
                alertLevel = .none
                connectionState = .offline(sanitizedError)
                return
            }
            if case .untrustedSocket = socketError {
                overview = nil
                health = nil
                overviewAlertLevel = .none
                alertLevel = .none
                connectionState = .offline(sanitizedError)
                errorBanner = sanitizedError
                return
            }
        }

        if overview == nil && health == nil {
            connectionState = .offline(sanitizedError)
        } else if consecutivePollFailures >= 2 {
            connectionState = .stale(sanitizedError)
        } else if !silent {
            errorBanner = sanitizedError
        }
    }

    /// Mode change requested from the picker. Switching to Live only asks for confirmation; the change
    /// is sent by `confirmLive(for:)`. Other modes are sent at once.
    func updateGrantMode(grant: GrantOverview, to newMode: GrantMode) async {
        if newMode == .live && grant.mode != .live {
            pendingLiveGrantID = grant.grantId
            return
        }
        if pendingLiveGrantID == grant.grantId {
            pendingLiveGrantID = nil
        }
        await applyGrantMode(grant: grant, to: newMode)
    }

    /// The owner confirmed Live for the grant that is waiting for it.
    func confirmLive(for grant: GrantOverview) async {
        guard pendingLiveGrantID == grant.grantId else { return }
        pendingLiveGrantID = nil
        await applyGrantMode(grant: grant, to: .live)
    }

    func cancelLiveConfirmation() {
        pendingLiveGrantID = nil
    }

    private func applyGrantMode(grant: GrantOverview, to newMode: GrantMode) async {
        guard grant.mode != newMode else { return }
        guard newMode.isKnown else { return }
        guard !updatingGrants.contains(grant.grantId) else { return }

        updatingGrants.insert(grant.grantId)
        errorBanner = nil
        statusBanner = nil

        // Optimistic update so the segmented picker feels instant. The override keeps an overview poll
        // that is already in flight (and so may carry the old mode) from undoing it (U15).
        let previousGrant = overview?.grants.first(where: { $0.grantId == grant.grantId })
        if let previousGrant {
            setGrantOverride(previousGrant.withMode(newMode), pending: true)
        }

        defer { updatingGrants.remove(grant.grantId) }

        do {
            let updated = try await api.updateGrantMode(grantID: grant.grantId, mode: newMode)
            // Apply the grant exactly as the server returned it (mode and effective mode).
            if updated.grantId == grant.grantId {
                setGrantOverride(updated, pending: false)
            } else {
                grantOverrides[grant.grantId] = nil
            }
            await refresh(silent: true)
        } catch {
            grantOverrides[grant.grantId] = nil
            if let previousGrant {
                applyGrantToOverview(previousGrant)
            }
            errorBanner = sanitizeDisplayText(error.localizedDescription, maxLength: 160)
        }
    }

    /// Grants changed by this app whose new state an older overview poll must not overwrite (U15).
    /// `generation` is the mutation counter when the change was made; `pending` while the PATCH runs.
    private struct GrantOverride {
        let grant: GrantOverview
        let generation: Int
        let pending: Bool
    }

    private var grantOverrides: [String: GrantOverride] = [:]
    private var grantMutationGeneration = 0

    private func setGrantOverride(_ grant: GrantOverview, pending: Bool) {
        grantMutationGeneration &+= 1
        grantOverrides[grant.grantId] = GrantOverride(
            grant: grant,
            generation: grantMutationGeneration,
            pending: pending
        )
        applyGrantToOverview(grant)
    }

    private func applyGrantToOverview(_ grant: GrantOverview) {
        guard let current = overview else { return }
        overview = current.replacingGrant(grant)
    }

    /// Applies grant changes newer than the poll that produced `fetched` (one that started at
    /// `startGeneration`), and forgets changes the poll already reflects.
    private func applyingGrantOverrides(to fetched: OverviewResponse, startGeneration: Int) -> OverviewResponse {
        var result = fetched
        for (id, entry) in grantOverrides {
            if entry.pending || entry.generation > startGeneration {
                result = result.replacingGrant(entry.grant)
            } else {
                grantOverrides[id] = nil
            }
        }
        return result
    }

    func refreshProvider(_ provider: ProviderOverview) async {
        let key = provider.id
        guard !refreshingProviders.contains(key) else { return }
        refreshingProviders.insert(key)
        errorBanner = nil
        statusBanner = nil
        defer { refreshingProviders.remove(key) }

        do {
            _ = try await api.refreshProvider(name: provider.provider, owner: provider.owner)
            let safeName = sanitizeDisplayText(provider.provider, maxLength: 60)
            statusBanner = "Refreshed \(safeName)"
            await refresh(silent: true)
        } catch {
            errorBanner = sanitizeDisplayText(error.localizedDescription, maxLength: 160)
        }
    }

    func openWebUI() async {
        guard !isOpeningWebUI else { return }
        isOpeningWebUI = true
        errorBanner = nil
        statusBanner = nil
        defer { isOpeningWebUI = false }

        do {
            let login = try await api.mintUILoginCode()
            guard let url = validateLoginURL(login.loginUrl) else {
                errorBanner = "Refused unsafe login URL returned by bouncer"
                return
            }
            _ = openURLHandler(url)
        } catch {
            errorBanner = sanitizeDisplayText(error.localizedDescription, maxLength: 160)
        }
    }

    /// The footer's service button: asks to confirm a restart while bouncer is reachable (or stale),
    /// starts it directly when it is offline.
    func requestServiceAction() async {
        if isConnected || isStale {
            await manageBrewService(.restart)
        } else {
            await manageBrewService(.start)
        }
    }

    /// Start runs at once; restart only shows the confirmation (see `confirmRestart()`).
    func manageBrewService(_ action: ServiceAction) async {
        if action == .restart {
            serviceManager = ServiceLauncher.detectServiceManager(homeDirectory: homeDirectory)
            confirmingRestart = serviceManager.supportsHomebrewActions
            return
        }
        await runBrewService(action)
    }

    func confirmRestart() async {
        guard confirmingRestart else { return }
        confirmingRestart = false
        await runBrewService(.restart)
    }

    func cancelRestart() {
        confirmingRestart = false
    }

    private func runBrewService(_ action: ServiceAction) async {
        guard !isManagingService else { return }
        serviceManager = ServiceLauncher.detectServiceManager(homeDirectory: homeDirectory)
        guard serviceManager.supportsHomebrewActions else {
            errorBanner = sanitizeDisplayText(
                "Service is \(serviceManager.statusDescription); refusing to run Homebrew services.",
                maxLength: 160
            )
            return
        }

        isManagingService = true
        errorBanner = nil
        statusBanner = action == .start ? "Starting bouncer service…" : "Restarting bouncer service…"
        defer { isManagingService = false }

        let result = await serviceRunner(action, homeDirectory)
        if result.exitCode == 0 {
            // Give bouncer a moment to bind bouncer.sock before polling
            try? await Task.sleep(for: .milliseconds(700))
            await refresh()
            if isConnected {
                statusBanner = action == .start ? "bouncer started" : "bouncer restarted"
            } else {
                try? await Task.sleep(for: .seconds(1))
                await refresh()
                statusBanner = isConnected
                    ? (action == .start ? "bouncer started" : "bouncer restarted")
                    : nil
            }
        } else {
            statusBanner = nil
            let fallback = "brew services \(action.rawValue) failed (exit \(result.exitCode))"
            errorBanner = result.output.isEmpty ? fallback : sanitizeDisplayText(result.output, maxLength: 160)
        }
    }
}

/// Refuses a second running copy (G6). `LSMultipleInstancesProhibited` in Info.plist stops a second
/// launch through Launch Services; this also covers a copy whose binary was started directly.
enum SingleInstanceGuard {
    struct Instance: Equatable, Sendable {
        let pid: pid_t
        let launchDate: Date?
    }

    /// True when another copy was started earlier (or at the same moment with a lower pid, or at an
    /// unknown time), so this copy should quit. Exactly one of two racing copies stays.
    static func shouldQuit(own: Instance, others: [Instance]) -> Bool {
        others.contains { other in
            guard other.pid != own.pid else { return false }
            guard let theirs = other.launchDate, let mine = own.launchDate else {
                return other.launchDate == nil ? true : other.pid < own.pid
            }
            return theirs < mine || (theirs == mine && other.pid < own.pid)
        }
    }

    @MainActor
    static func anotherCopyIsRunning() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let me = NSRunningApplication.current
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != me.processIdentifier }
            .map { Instance(pid: $0.processIdentifier, launchDate: $0.launchDate) }
        return shouldQuit(own: Instance(pid: me.processIdentifier, launchDate: me.launchDate), others: others)
    }
}

final class BouncerAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if MainActor.assumeIsolated({ SingleInstanceGuard.anotherCopyIsRunning() }) {
            NSApp.terminate(nil)
            return
        }
        Task { @MainActor in
            BouncerAppModel.shared.startMonitoring()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Task { @MainActor in
            BouncerAppModel.shared.stopMonitoring()
        }
    }
}

@main
struct BouncerApp: App {
    @NSApplicationDelegateAdaptor(BouncerAppDelegate.self) private var appDelegate
    @State private var model = BouncerAppModel.shared

    var body: some Scene {
        MenuBarExtra {
            PopoverView(model: model)
        } label: {
            BouncerMenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct BouncerMenuBarLabel: View {
    let model: BouncerAppModel

    private static let templateImage: NSImage? = BouncerResources.menuBarTemplateImage()
    private static let warningImage: NSImage? = templateImage.map {
        BouncerResources.menuBarBadgedImage(baseTemplate: $0, critical: false)
    }
    private static let criticalImage: NSImage? = templateImage.map {
        BouncerResources.menuBarBadgedImage(baseTemplate: $0, critical: true)
    }

    var body: some View {
        Group {
            if model.hasCriticalAlert, let critical = Self.criticalImage {
                Image(nsImage: critical)
            } else if model.hasAttentionAlert, let warning = Self.warningImage {
                Image(nsImage: warning)
            } else if let template = Self.templateImage {
                Image(nsImage: template)
            } else {
                Image(systemName: "door.left.hand.open")
            }
        }
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        if model.isStale {
            return "bouncer (Stale)"
        }
        if !model.isConnected {
            return "bouncer (Offline)"
        }
        if model.hasCriticalAlert {
            return "bouncer (Provider needs auth)"
        }
        if model.hasAttentionAlert {
            return "bouncer (Attention needed)"
        }
        return "bouncer (Connected)"
    }
}
