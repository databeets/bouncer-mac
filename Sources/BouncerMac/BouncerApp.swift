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

enum AlertLevel: Equatable, Sendable {
    case none
    case attention
    case critical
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

    private var pollTask: Task<Void, Never>?
    private var pollInFlight = false

    init(
        api: BouncerAPI = BouncerAPI(),
        homeDirectory: String = NSHomeDirectory(),
        serviceManager: ServiceManagerKind? = nil,
        openURLHandler: (@MainActor (URL) -> Bool)? = nil
    ) {
        self.api = api
        self.homeDirectory = homeDirectory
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

    /// Lightweight poll while popover is closed (`GET /health`); full overview while open (`GET /admin/overview`).
    func poll(silent: Bool = true) async {
        if isPopoverOpen {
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
            if fetched.hasCriticalAlert {
                alertLevel = .critical
            } else if fetched.hasAttentionAlert {
                alertLevel = .attention
            } else {
                alertLevel = .none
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

        do {
            let fetched = try await api.fetchOverview()
            overview = fetched
            consecutivePollFailures = 0
            connectionState = .connected
            if fetched.hasCriticalAlert {
                alertLevel = .critical
            } else if fetched.hasAttentionAlert {
                alertLevel = .attention
            } else {
                alertLevel = .none
            }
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
                alertLevel = .none
                connectionState = .offline(sanitizedError)
                return
            }
            if case .untrustedSocket = socketError {
                overview = nil
                health = nil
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

    func updateGrantMode(grant: GrantOverview, to newMode: GrantMode) async {
        guard grant.mode != newMode else { return }
        guard newMode.isKnown else { return }
        guard !updatingGrants.contains(grant.grantId) else { return }

        updatingGrants.insert(grant.grantId)
        errorBanner = nil
        statusBanner = nil

        // Optimistic update so the segmented picker feels instant
        let previousOverview = overview
        if let current = overview {
            let updatedGrants = current.grants.map { item -> GrantOverview in
                guard item.grantId == grant.grantId else { return item }
                return GrantOverview(
                    grantId: item.grantId,
                    name: item.name,
                    persistent: item.persistent,
                    owner: item.owner,
                    workflow: item.workflow,
                    lane: item.lane,
                    runId: item.runId,
                    allowedTools: item.allowedTools,
                    allowedProviders: item.allowedProviders,
                    mode: newMode,
                    effectiveMode: item.effectiveMode,
                    createdAt: item.createdAt,
                    expiresAt: item.expiresAt,
                    expiresInSeconds: item.expiresInSeconds,
                    revoked: item.revoked,
                    lastSeenAt: item.lastSeenAt,
                    lastSeenClient: item.lastSeenClient,
                    mcpUrlMasked: item.mcpUrlMasked
                )
            }
            overview = OverviewResponse(
                serverTime: current.serverTime,
                overallStatus: current.overallStatus,
                allowDynamicProviders: current.allowDynamicProviders,
                configPath: current.configPath,
                tokenStoreBackend: current.tokenStoreBackend,
                providers: current.providers,
                grants: updatedGrants,
                summary: current.summary
            )
        }

        defer { updatingGrants.remove(grant.grantId) }

        do {
            _ = try await api.updateGrantMode(grantID: grant.grantId, mode: newMode)
            await refresh(silent: true)
        } catch {
            overview = previousOverview
            errorBanner = sanitizeDisplayText(error.localizedDescription, maxLength: 160)
        }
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

    func manageBrewService(_ action: ServiceAction) async {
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

        let result = await ServiceLauncher.runBrewServices(action: action, homeDirectory: homeDirectory)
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

final class BouncerAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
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
