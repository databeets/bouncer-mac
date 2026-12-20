import AppKit
import SwiftUI

struct PopoverView: View {
    let model: BouncerAppModel

    @Environment(\.colorScheme) private var colorScheme
    @State private var copiedHint = false
    @State private var pendingLiveGrantID: String?
    @State private var confirmingRestart = false

    private var startHintCommand: String {
        switch model.serviceManager {
        case .homebrew:
            return "brew services start databeets/tap/bouncer"
        case .customLaunchAgent(let path):
            let label = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            return "launchctl kickstart -k gui/$(id -u)/\(label)"
        case .none:
            return "bouncer serve"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            if model.isStale {
                bannerRow(
                    text: "Stale — unable to reach bouncer",
                    tint: .orange,
                    systemImage: "exclamationmark.triangle.fill"
                )
            }

            if let errorBanner = model.errorBanner {
                bannerRow(
                    text: sanitizeDisplayText(errorBanner, maxLength: 160),
                    tint: .red,
                    systemImage: "exclamationmark.triangle.fill"
                )
            } else if let statusBanner = model.statusBanner {
                bannerRow(
                    text: sanitizeDisplayText(statusBanner, maxLength: 160),
                    tint: .secondary,
                    systemImage: "checkmark.circle.fill"
                )
            }

            if model.connectionState.hasDisplayableData, model.overview != nil {
                connectedBody
                    .opacity(model.isStale ? 0.8 : 1.0)
            } else {
                offlineBody
            }

            if confirmingRestart && model.supportsHomebrewServiceControl {
                restartConfirmationBar
            }

            Divider()
            footerSection
        }
        .padding(14)
        .frame(width: 360)
        .onAppear {
            model.setPopoverOpen(true)
            Task {
                await model.refresh()
            }
        }
        .onDisappear {
            model.setPopoverOpen(false)
            pendingLiveGrantID = nil
            confirmingRestart = false
        }
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            Group {
                if let icon = BouncerResources.appIconImage(for: colorScheme) {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                } else {
                    Image(systemName: "door.left.hand.open")
                        .resizable()
                        .scaledToFit()
                        .padding(4)
                        .foregroundStyle(.yellow)
                }
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 1) {
                Text("bouncer")
                    .font(.headline)
                Text("MCP Auth Gateway")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 5) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                Text(model.connectionState.pillLabel)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .help(model.socketPath)

            Button {
                Task { await model.refresh() }
            } label: {
                if model.isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
            }
            .buttonStyle(.borderless)
            .disabled(model.isRefreshing)
            .help("Refresh overview")
        }
    }

    private var statusDotColor: Color {
        switch model.connectionState {
        case .connecting:
            return .secondary
        case .connected:
            if model.hasCriticalAlert { return .red }
            if model.hasAttentionAlert { return .orange }
            return .green
        case .stale:
            return .orange
        case .offline:
            return .orange
        }
    }

    private var connectedBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let summary = model.overview?.summary, summary.total > 0 {
                auditSummaryStrip(summary)
            }

            grantsSection
            Divider()
            providersSection
        }
    }

    private func auditSummaryStrip(_ summary: AuditSummary) -> some View {
        HStack(spacing: 6) {
            statBadge(label: "Allowed", count: summary.allowed, tint: .green)
            statBadge(label: "Shadow", count: summary.shadowed, tint: .orange)
            statBadge(label: "Denied", count: summary.denied, tint: .red)
            if summary.needsAuth + summary.error > 0 {
                statBadge(label: "Alerts", count: summary.needsAuth + summary.error, tint: .purple)
            }
        }
    }

    private func statBadge(label: String, count: Int, tint: Color) -> some View {
        HStack(spacing: 4) {
            Text("\(count)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(count > 0 ? tint : .secondary)
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity)
        .background(
            (count > 0 ? tint.opacity(0.11) : Color.secondary.opacity(0.07)),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
    }

    private var grantsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Grants")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(model.activeGrants.count) active")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            if model.activeGrants.isEmpty {
                Text("No active grants")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(model.activeGrants) { grant in
                            grantRow(grant)
                        }
                    }
                }
                .frame(maxHeight: 190)
            }
        }
    }

    private func grantRow(_ grant: GrantOverview) -> some View {
        let safeDisplayName = sanitizeDisplayText(grant.displayName, maxLength: 60)
        let isPendingLive = pendingLiveGrantID == grant.grantId

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(safeDisplayName)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if let eff = grant.effectiveMode, eff != grant.mode {
                            Text("eff: \(eff.shortLabel)")
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(
                                    (eff == .live ? Color.red : Color.orange).opacity(0.16),
                                    in: Capsule()
                                )
                                .foregroundStyle(eff == .live ? .red : .orange)
                                .help("Effective mode overridden by policy rules: \(eff.shortLabel)")
                        }
                    }

                    if let subtitle = grantSubtitle(grant) {
                        Text(subtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if grant.mode.isKnown {
                    Picker(
                        "Mode",
                        selection: Binding(
                            get: { grant.mode },
                            set: { newMode in
                                if newMode == .live && grant.mode != .live {
                                    pendingLiveGrantID = grant.grantId
                                } else {
                                    if pendingLiveGrantID == grant.grantId {
                                        pendingLiveGrantID = nil
                                    }
                                    Task { await model.updateGrantMode(grant: grant, to: newMode) }
                                }
                            }
                        )
                    ) {
                        ForEach(GrantMode.standardCases) { mode in
                            Text(mode.shortLabel).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.mini)
                    .frame(width: 146)
                    .disabled(model.updatingGrants.contains(grant.grantId) || model.isStale)
                } else {
                    Text(grant.mode.shortLabel)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.7), in: Capsule())
                        .help("Unrecognized grant mode: \(grant.mode.shortLabel)")
                }
            }

            if isPendingLive {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                    Text("Enable Live write access?")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    Button("Cancel") {
                        pendingLiveGrantID = nil
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                    Button("Confirm Live") {
                        pendingLiveGrantID = nil
                        Task { await model.updateGrantMode(grant: grant, to: .live) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func grantSubtitle(_ grant: GrantOverview) -> String? {
        var parts: [String] = []
        if let client = grant.lastSeenClient, !client.isEmpty {
            parts.append(sanitizeDisplayText(client, maxLength: 48))
        } else if let lane = grant.lane, !lane.isEmpty {
            parts.append(sanitizeDisplayText(lane, maxLength: 48))
        } else if !grant.allowedProviders.isEmpty {
            let joined = grant.allowedProviders.map { sanitizeDisplayText($0, maxLength: 24) }.joined(separator: ", ")
            parts.append(sanitizeDisplayText(joined, maxLength: 48))
        }
        if let countdown = BouncerFormatting.expiryCountdown(seconds: grant.expiresInSeconds) {
            parts.append(countdown == "expired" ? "expired" : "exp \(countdown)")
        } else if grant.persistent {
            parts.append("persistent")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var providersSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Providers")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(model.providers.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            if model.providers.isEmpty {
                Text("No providers configured")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(model.providers) { provider in
                            providerRow(provider)
                        }
                    }
                }
                .frame(maxHeight: 170)
            }
        }
    }

    private func providerRow(_ provider: ProviderOverview) -> some View {
        let safeProviderName = sanitizeDisplayText(provider.provider, maxLength: 60)

        return HStack(spacing: 8) {
            Circle()
                .fill(providerDotColor(provider))
                .frame(width: 7, height: 7)

            Text(safeProviderName)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)

            if provider.savePending {
                let saveHelp = provider.saveError.map { sanitizeDisplayText($0, maxLength: 120) }
                    ?? "Token save pending"
                Image(systemName: "externaldrive.badge.exclamationmark")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .help(saveHelp)
            }

            if let discErr = provider.discoveryError, !discErr.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .help("Discovery error: \(sanitizeDisplayText(discErr, maxLength: 120))")
            }

            Spacer(minLength: 4)

            if let meta = providerExpiryLabel(provider) {
                Text(sanitizeDisplayText(meta, maxLength: 32))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(provider.requiresAttention ? providerDotColor(provider) : .secondary)
            }

            if provider.tools.total > 0 {
                Text("\(provider.tools.total) tools")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            if provider.canRefresh {
                Button {
                    Task { await model.refreshProvider(provider) }
                } label: {
                    if model.refreshingProviders.contains(provider.id) {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 12, height: 12)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(.borderless)
                .disabled(model.refreshingProviders.contains(provider.id) || model.isStale)
                .help("Refresh OAuth token for \(safeProviderName)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .help(providerTooltip(provider))
    }

    private func providerDotColor(_ provider: ProviderOverview) -> Color {
        if provider.isCriticalAlert {
            return .red
        }
        if provider.requiresAttention || provider.status == "expiring_soon" {
            return .orange
        }
        if provider.status == "healthy" || provider.status == "static" {
            return .green
        }
        return .secondary
    }

    private func providerExpiryLabel(_ provider: ProviderOverview) -> String? {
        if provider.needsAuth || provider.status == "missing" || provider.status == "revoked" {
            return "needs auth"
        }
        if let countdown = BouncerFormatting.expiryCountdown(seconds: provider.expiresInSeconds) {
            return countdown
        }
        if provider.status == "static" {
            return "static"
        }
        return sanitizeDisplayText(provider.status, maxLength: 24)
    }

    private func providerTooltip(_ provider: ProviderOverview) -> String {
        let safeName = sanitizeDisplayText(provider.provider, maxLength: 60)
        let safeStatus = sanitizeDisplayText(provider.status, maxLength: 32)
        var lines = ["\(safeName) — \(safeStatus)"]
        if provider.tools.total > 0 {
            lines.append("Tools: \(provider.tools.total) (\(provider.tools.readOnly) read-only, \(provider.tools.write) write)")
        }
        if provider.savePending {
            let safeSaveErr = provider.saveError.map { sanitizeDisplayText($0, maxLength: 120) } ?? "retry queued"
            lines.append("Save pending: \(safeSaveErr)")
        }
        if let discErr = provider.discoveryError, !discErr.isEmpty {
            lines.append("Discovery: \(sanitizeDisplayText(discErr, maxLength: 120))")
        }
        if let reason = provider.reason, !reason.isEmpty {
            lines.append(sanitizeDisplayText(reason, maxLength: 120))
        }
        return lines.joined(separator: "\n")
    }

    private var offlineBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "bolt.horizontal.circle")
                    .font(.title3)
                    .foregroundStyle(.orange)

                VStack(alignment: .leading, spacing: 3) {
                    Text("bouncer daemon is offline")
                        .font(.callout.weight(.semibold))
                    Text("Could not connect to \(model.socketPath)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }

            if model.supportsHomebrewServiceControl {
                Button {
                    Task { await model.manageBrewService(.start) }
                } label: {
                    HStack(spacing: 6) {
                        if model.isManagingService {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.caption)
                        }
                        Text(model.isManagingService ? "Starting bouncer…" : "Start bouncer service")
                            .font(.caption.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(model.isManagingService)
            } else {
                Text(model.serviceManager.statusDescription)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Text(startHintCommand)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                Spacer(minLength: 4)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(startHintCommand, forType: .string)
                    copiedHint = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copiedHint = false
                    }
                } label: {
                    Image(systemName: copiedHint ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
                .help("Copy start command")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .padding(.vertical, 4)
    }

    private var restartConfirmationBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.caption2)
                .foregroundStyle(.orange)
            Text("Restart bouncer service?")
                .font(.caption2.weight(.medium))
            Spacer()
            Button("Cancel") {
                confirmingRestart = false
            }
            .buttonStyle(.borderless)
            .font(.caption2)
            .foregroundStyle(.secondary)

            Button("Confirm Restart") {
                confirmingRestart = false
                Task { await model.manageBrewService(.restart) }
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.mini)
            .disabled(model.isManagingService)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func bannerRow(text: String, tint: Color, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.caption2)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption2)
                .foregroundStyle(tint == .red ? .red : .secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var footerSection: some View {
        HStack(spacing: 10) {
            Button {
                Task { await model.openWebUI() }
            } label: {
                Label("Open Web UI", systemImage: "safari")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .disabled(!model.isConnected || model.isOpeningWebUI)
            .help("Mint a single-use login code over bouncer.sock and open the dashboard")

            if model.supportsHomebrewServiceControl {
                Button {
                    if model.isConnected || model.isStale {
                        confirmingRestart = true
                    } else {
                        Task { await model.manageBrewService(.start) }
                    }
                } label: {
                    Text((model.isConnected || model.isStale) ? "Restart Service" : "Start Service")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(model.isManagingService)
                .help("brew services \((model.isConnected || model.isStale) ? "restart" : "start") databeets/tap/bouncer")
            } else {
                Text(model.serviceManager.statusDescription)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            Button("Quit") {
                NSApp.terminate(nil)
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}
