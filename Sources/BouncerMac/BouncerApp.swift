import AppKit
import Foundation
import SwiftUI

enum ServiceAction: String, Sendable {
    case start
    case restart
}

enum ConnectionState: Equatable, Sendable {
    case connecting
    case connected
    case offline(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var pillLabel: String {
        switch self {
        case .connecting: return "Connecting"
        case .connected: return "Connected"
        case .offline: return "Offline"
        }
    }
}

@MainActor
@Observable
final class BouncerAppModel {
    static let shared = BouncerAppModel()

    let api: BouncerAPI

    private(set) var overview: OverviewResponse?
    private(set) var connectionState: ConnectionState = .connecting
    private(set) var isRefreshing = false
    private(set) var refreshingProviders: Set<String> = []
    private(set) var updatingGrants: Set<String> = []
    private(set) var isOpeningWebUI = false
    private(set) var isManagingService = false
    private(set) var statusBanner: String?
    private(set) var errorBanner: String?

    private var pollTask: Task<Void, Never>?

    init(api: BouncerAPI = BouncerAPI()) {
        self.api = api
    }

    var socketPath: String {
        api.socketPath
    }

    var isConnected: Bool {
        connectionState.isConnected
    }

    var activeGrants: [GrantOverview] {
        overview?.activeGrants ?? []
    }

    var providers: [ProviderOverview] {
        overview?.providers ?? []
    }

    var hasAttentionAlert: Bool {
        guard isConnected, let overview else { return false }
        return overview.hasAttentionAlert
    }

    var hasCriticalAlert: Bool {
        guard isConnected, let overview else { return false }
        return overview.hasCriticalAlert
    }

    func startMonitoring() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                if Task.isCancelled { break }
                await self.refresh(silent: true)
            }
        }
    }

    func stopMonitoring() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refresh(silent: Bool = false) async {
        if !silent {
            isRefreshing = true
        }
        defer {
            if !silent {
                isRefreshing = false
            }
        }

        do {
            let fetched = try await api.fetchOverview()
            overview = fetched
            connectionState = .connected
            if !silent {
                errorBanner = nil
            }
        } catch let socketError as UnixSocketHTTPError where socketError.isOffline {
            overview = nil
            connectionState = .offline(socketError.localizedDescription)
        } catch {
            if overview == nil {
                connectionState = .offline(error.localizedDescription)
            } else if !silent {
                errorBanner = error.localizedDescription
            }
        }
    }

    func updateGrantMode(grant: GrantOverview, to newMode: GrantMode) async {
        guard grant.mode != newMode else { return }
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
            errorBanner = error.localizedDescription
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
            statusBanner = "Refreshed \(provider.provider)"
            await refresh(silent: true)
        } catch {
            errorBanner = error.localizedDescription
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
            guard let url = URL(string: login.loginUrl) else {
                errorBanner = "Invalid login URL returned by bouncer"
                return
            }
            NSWorkspace.shared.open(url)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func manageBrewService(_ action: ServiceAction) async {
        guard !isManagingService else { return }
        isManagingService = true
        errorBanner = nil
        statusBanner = action == .start ? "Starting bouncer service…" : "Restarting bouncer service…"
        defer { isManagingService = false }

        let result = await Self.runBrewServices(action: action)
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
            errorBanner = result.output.isEmpty
                ? "brew services \(action.rawValue) failed (exit \(result.exitCode))"
                : result.output
        }
    }

    private struct ProcessResult: Sendable {
        let exitCode: Int32
        let output: String
    }

    private static func runBrewServices(action: ServiceAction) async -> ProcessResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let brewCandidates = [
                    "/opt/homebrew/bin/brew",
                    "/usr/local/bin/brew",
                ]
                let brewPath = brewCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }

                let process = Process()
                if let brewPath {
                    process.executableURL = URL(fileURLWithPath: brewPath)
                    process.arguments = ["services", action.rawValue, "databeets/tap/bouncer"]
                } else {
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    process.arguments = ["brew", "services", action.rawValue, "databeets/tap/bouncer"]
                }

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe

                do {
                    try process.run()
                    process.waitUntilExit()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    let text = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(
                        returning: ProcessResult(exitCode: process.terminationStatus, output: text)
                    )
                } catch {
                    continuation.resume(
                        returning: ProcessResult(exitCode: -1, output: error.localizedDescription)
                    )
                }
            }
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
