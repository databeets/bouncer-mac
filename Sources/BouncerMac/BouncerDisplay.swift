import Foundation

/// The effective-mode badge on a grant row, shown when the effective mode differs from the grant's
/// own mode. Live-capable modes are shown in red with the full server text in the tooltip (U15).
public struct EffectiveModeBadge: Equatable, Sendable {
    public let label: String
    public let tooltip: String
    public let isLiveCapable: Bool

    public init?(grant: GrantOverview) {
        guard let eff = grant.effectiveMode, eff != grant.mode else { return nil }
        isLiveCapable = eff.isLiveCapable
        label = "eff: \(eff.effectiveLabel)"
        let fullText = sanitizeDisplayText(eff.rawValue, maxLength: 120)
        tooltip = isLiveCapable
            ? "Effective mode: \(fullText). Policy rules let some or all calls run live (writes reach the provider)."
            : "Effective mode overridden by policy rules: \(fullText)"
    }
}

/// Every server-supplied string shown in a grant row, already cleaned and capped (T11). The view
/// renders only these, so the cleaning is testable where the view uses it.
public struct GrantRowText: Equatable, Sendable {
    public let title: String
    public let subtitle: String?
    /// Label and tooltip for a mode the app does not know (no picker is shown then).
    public let unknownModeLabel: String
    public let unknownModeHelp: String

    public init(grant: GrantOverview) {
        title = sanitizeDisplayText(grant.displayName, maxLength: 60)
        unknownModeLabel = grant.mode.shortLabel
        unknownModeHelp = "Unrecognized grant mode: \(sanitizeDisplayText(grant.mode.rawValue, maxLength: 60))"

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
        subtitle = parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Every server-supplied string shown in a provider row, already cleaned and capped (T11).
public struct ProviderRowText: Equatable, Sendable {
    public let name: String
    public let expiryLabel: String?
    public let saveHelp: String
    public let discoveryHelp: String?
    public let refreshHelp: String
    public let tooltip: String

    public init(provider: ProviderOverview) {
        let safeName = sanitizeDisplayText(provider.provider, maxLength: 60)
        name = safeName
        refreshHelp = "Refresh OAuth token for \(safeName)"
        saveHelp = provider.saveError.map { sanitizeDisplayText($0, maxLength: 120) } ?? "Token save pending"
        if let discErr = provider.discoveryError, !discErr.isEmpty {
            discoveryHelp = "Discovery error: \(sanitizeDisplayText(discErr, maxLength: 120))"
        } else {
            discoveryHelp = nil
        }

        if provider.needsAuth || provider.status == "missing" || provider.status == "revoked" {
            expiryLabel = "needs auth"
        } else if let countdown = BouncerFormatting.expiryCountdown(seconds: provider.expiresInSeconds) {
            expiryLabel = countdown
        } else if provider.status == "static" {
            expiryLabel = "static"
        } else {
            expiryLabel = sanitizeDisplayText(provider.status, maxLength: 24)
        }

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
        tooltip = lines.joined(separator: "\n")
    }
}
