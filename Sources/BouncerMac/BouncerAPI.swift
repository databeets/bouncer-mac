import Foundation

public enum GrantMode: Equatable, Hashable, Sendable, Identifiable {
    case readonly
    case shadow
    case live
    case unknown(String)

    public static let standardCases: [GrantMode] = [.readonly, .shadow, .live]

    public var rawValue: String {
        switch self {
        case .readonly: return "readonly"
        case .shadow: return "shadow"
        case .live: return "live"
        case .unknown(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue.lowercased() {
        case "readonly": self = .readonly
        case "shadow": self = .shadow
        case "live": self = .live
        default: self = .unknown(rawValue)
        }
    }

    public var id: String { rawValue }

    public var isKnown: Bool {
        if case .unknown = self { return false }
        return true
    }

    public var shortLabel: String {
        switch self {
        case .readonly: return "RO"
        case .shadow: return "Shadow"
        case .live: return "Live"
        case .unknown(let value): return sanitizeDisplayText(value, maxLength: 18)
        }
    }

    /// True when calls under this (effective) mode can run live: `live` itself, or any server text
    /// that adds live rules, such as `readonly (+live rules)` or `shadow (+live rules)` (U15).
    /// Errs towards true for anything that mentions live rules.
    public var isLiveCapable: Bool {
        let lower = rawValue.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return lower == "live" || lower.hasPrefix("live ") || lower.contains("+live")
    }

    /// Short, untruncated label for an effective-mode badge: `Live`, `read-only + live rules`,
    /// `shadow + live rules`; other unknown values are cleaned and capped.
    public var effectiveLabel: String {
        switch self {
        case .readonly, .shadow, .live:
            return shortLabel
        case .unknown(let value):
            guard isLiveCapable else { return sanitizeDisplayText(value, maxLength: 18) }
            let base = value.split(separator: "(", maxSplits: 1).first
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
            switch base {
            case "readonly", "read-only", "read_only": return "read-only + live rules"
            case "shadow": return "shadow + live rules"
            case "live", "": return "live rules"
            default: return sanitizeDisplayText(base, maxLength: 12) + " + live rules"
            }
        }
    }
}

extension GrantMode: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct ToolCounts: Codable, Sendable, Equatable {
    public let total: Int
    public let readOnly: Int
    public let write: Int

    enum CodingKeys: String, CodingKey {
        case total
        case readOnly = "read_only"
        case write
    }

    public init(total: Int = 0, readOnly: Int = 0, write: Int = 0) {
        self.total = total
        self.readOnly = readOnly
        self.write = write
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        total = try c.decodeIfPresent(Int.self, forKey: .total) ?? 0
        readOnly = try c.decodeIfPresent(Int.self, forKey: .readOnly) ?? 0
        write = try c.decodeIfPresent(Int.self, forKey: .write) ?? 0
    }
}

public struct ProviderOverview: Codable, Sendable, Equatable, Identifiable {
    public let provider: String
    public let owner: String?
    public let mcpUrl: String?
    public let authMode: String?
    public let status: String
    public let needsAuth: Bool
    public let expiresAt: Double?
    public let expiresInSeconds: Double?
    public let refreshCount: Int
    public let hasRefreshToken: Bool
    public let canRefresh: Bool
    public let lastRefreshedAt: Double?
    public let loginUrl: String?
    public let reason: String?
    public let savePending: Bool
    public let saveError: String?
    public let discoveryError: String?
    public let tools: ToolCounts

    public var id: String {
        if let owner, !owner.isEmpty {
            return "\(owner):\(provider)"
        }
        return provider
    }

    public var requiresAttention: Bool {
        if needsAuth { return true }
        if status == "missing" || status == "revoked" || status == "expired" {
            return true
        }
        if savePending { return true }
        if let discoveryError, !discoveryError.isEmpty { return true }
        return false
    }

    public var isCriticalAlert: Bool {
        needsAuth || status == "missing" || status == "revoked"
    }

    enum CodingKeys: String, CodingKey {
        case provider
        case owner
        case mcpUrl = "mcp_url"
        case authMode = "auth_mode"
        case status
        case needsAuth = "needs_auth"
        case expiresAt = "expires_at"
        case expiresInSeconds = "expires_in_seconds"
        case refreshCount = "refresh_count"
        case hasRefreshToken = "has_refresh_token"
        case canRefresh = "can_refresh"
        case lastRefreshedAt = "last_refreshed_at"
        case loginUrl = "login_url"
        case reason
        case savePending = "save_pending"
        case saveError = "save_error"
        case discoveryError = "discovery_error"
        case tools
    }

    public init(
        provider: String,
        owner: String? = nil,
        mcpUrl: String? = nil,
        authMode: String? = nil,
        status: String,
        needsAuth: Bool = false,
        expiresAt: Double? = nil,
        expiresInSeconds: Double? = nil,
        refreshCount: Int = 0,
        hasRefreshToken: Bool = false,
        canRefresh: Bool = false,
        lastRefreshedAt: Double? = nil,
        loginUrl: String? = nil,
        reason: String? = nil,
        savePending: Bool = false,
        saveError: String? = nil,
        discoveryError: String? = nil,
        tools: ToolCounts = ToolCounts()
    ) {
        self.provider = provider
        self.owner = owner
        self.mcpUrl = mcpUrl
        self.authMode = authMode
        self.status = status
        self.needsAuth = needsAuth
        self.expiresAt = expiresAt
        self.expiresInSeconds = expiresInSeconds
        self.refreshCount = refreshCount
        self.hasRefreshToken = hasRefreshToken
        self.canRefresh = canRefresh
        self.lastRefreshedAt = lastRefreshedAt
        self.loginUrl = loginUrl
        self.reason = reason
        self.savePending = savePending
        self.saveError = saveError
        self.discoveryError = discoveryError
        self.tools = tools
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(String.self, forKey: .provider)
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        mcpUrl = try c.decodeIfPresent(String.self, forKey: .mcpUrl)
        authMode = try c.decodeIfPresent(String.self, forKey: .authMode)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "unknown"
        needsAuth = try c.decodeIfPresent(Bool.self, forKey: .needsAuth) ?? false
        expiresAt = try c.decodeIfPresent(Double.self, forKey: .expiresAt)
        expiresInSeconds = try c.decodeIfPresent(Double.self, forKey: .expiresInSeconds)
        refreshCount = try c.decodeIfPresent(Int.self, forKey: .refreshCount) ?? 0
        hasRefreshToken = try c.decodeIfPresent(Bool.self, forKey: .hasRefreshToken) ?? false
        canRefresh = try c.decodeIfPresent(Bool.self, forKey: .canRefresh) ?? false
        lastRefreshedAt = try c.decodeIfPresent(Double.self, forKey: .lastRefreshedAt)
        loginUrl = try c.decodeIfPresent(String.self, forKey: .loginUrl)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        savePending = try c.decodeIfPresent(Bool.self, forKey: .savePending) ?? false
        saveError = try c.decodeIfPresent(String.self, forKey: .saveError)
        discoveryError = try c.decodeIfPresent(String.self, forKey: .discoveryError)
        tools = try c.decodeIfPresent(ToolCounts.self, forKey: .tools) ?? ToolCounts()
    }
}

public struct GrantOverview: Codable, Sendable, Equatable, Identifiable {
    public let grantId: String
    public let name: String?
    public let persistent: Bool
    public let owner: String?
    public let workflow: String?
    public let lane: String?
    public let runId: String?
    public let allowedTools: [String]
    public let allowedProviders: [String]
    public let mode: GrantMode
    public let effectiveMode: GrantMode?
    public let createdAt: Double?
    public let expiresAt: Double?
    public let expiresInSeconds: Double?
    public let revoked: Bool
    public let lastSeenAt: Double?
    public let lastSeenClient: String?
    public let mcpUrlMasked: String?

    public var id: String { grantId }

    public var displayName: String {
        if let name, !name.isEmpty {
            return name
        }
        return grantId
    }

    public var isActive: Bool {
        !revoked
    }

    enum CodingKeys: String, CodingKey {
        case grantId = "grant_id"
        case name
        case persistent
        case owner
        case workflow
        case lane
        case runId = "run_id"
        case allowedTools = "allowed_tools"
        case allowedProviders = "allowed_providers"
        case mode
        case effectiveMode = "effective_mode"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case expiresInSeconds = "expires_in_seconds"
        case revoked
        case lastSeenAt = "last_seen_at"
        case lastSeenClient = "last_seen_client"
        case mcpUrlMasked = "mcp_url_masked"
    }

    public init(
        grantId: String,
        name: String? = nil,
        persistent: Bool = false,
        owner: String? = nil,
        workflow: String? = nil,
        lane: String? = nil,
        runId: String? = nil,
        allowedTools: [String] = [],
        allowedProviders: [String] = [],
        mode: GrantMode,
        effectiveMode: GrantMode? = nil,
        createdAt: Double? = nil,
        expiresAt: Double? = nil,
        expiresInSeconds: Double? = nil,
        revoked: Bool = false,
        lastSeenAt: Double? = nil,
        lastSeenClient: String? = nil,
        mcpUrlMasked: String? = nil
    ) {
        self.grantId = grantId
        self.name = name
        self.persistent = persistent
        self.owner = owner
        self.workflow = workflow
        self.lane = lane
        self.runId = runId
        self.allowedTools = allowedTools
        self.allowedProviders = allowedProviders
        self.mode = mode
        self.effectiveMode = effectiveMode
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.expiresInSeconds = expiresInSeconds
        self.revoked = revoked
        self.lastSeenAt = lastSeenAt
        self.lastSeenClient = lastSeenClient
        self.mcpUrlMasked = mcpUrlMasked
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grantId = try c.decode(String.self, forKey: .grantId)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        persistent = try c.decodeIfPresent(Bool.self, forKey: .persistent) ?? false
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        workflow = try c.decodeIfPresent(String.self, forKey: .workflow)
        lane = try c.decodeIfPresent(String.self, forKey: .lane)
        runId = try c.decodeIfPresent(String.self, forKey: .runId)
        allowedTools = try c.decodeIfPresent([String].self, forKey: .allowedTools) ?? []
        allowedProviders = try c.decodeIfPresent([String].self, forKey: .allowedProviders) ?? []
        mode = try c.decode(GrantMode.self, forKey: .mode)
        effectiveMode = try c.decodeIfPresent(GrantMode.self, forKey: .effectiveMode)
        createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt)
        expiresAt = try c.decodeIfPresent(Double.self, forKey: .expiresAt)
        expiresInSeconds = try c.decodeIfPresent(Double.self, forKey: .expiresInSeconds)
        revoked = try c.decodeIfPresent(Bool.self, forKey: .revoked) ?? false
        lastSeenAt = try c.decodeIfPresent(Double.self, forKey: .lastSeenAt)
        lastSeenClient = try c.decodeIfPresent(String.self, forKey: .lastSeenClient)
        mcpUrlMasked = try c.decodeIfPresent(String.self, forKey: .mcpUrlMasked)
    }
}

extension GrantOverview {
    /// A copy with a different mode (used for the optimistic update before the server answers).
    func withMode(_ newMode: GrantMode) -> GrantOverview {
        GrantOverview(
            grantId: grantId,
            name: name,
            persistent: persistent,
            owner: owner,
            workflow: workflow,
            lane: lane,
            runId: runId,
            allowedTools: allowedTools,
            allowedProviders: allowedProviders,
            mode: newMode,
            effectiveMode: effectiveMode,
            createdAt: createdAt,
            expiresAt: expiresAt,
            expiresInSeconds: expiresInSeconds,
            revoked: revoked,
            lastSeenAt: lastSeenAt,
            lastSeenClient: lastSeenClient,
            mcpUrlMasked: mcpUrlMasked
        )
    }
}

extension OverviewResponse {
    /// A copy with the grant of the same id replaced (no-op if the grant is not listed).
    func replacingGrant(_ grant: GrantOverview) -> OverviewResponse {
        guard grants.contains(where: { $0.grantId == grant.grantId }) else { return self }
        return OverviewResponse(
            serverTime: serverTime,
            overallStatus: overallStatus,
            allowDynamicProviders: allowDynamicProviders,
            configPath: configPath,
            tokenStoreBackend: tokenStoreBackend,
            providers: providers,
            grants: grants.map { $0.grantId == grant.grantId ? grant : $0 },
            summary: summary
        )
    }
}

public struct AuditSummary: Codable, Sendable, Equatable {
    public let allowed: Int
    public let shadowed: Int
    public let denied: Int
    public let needsAuth: Int
    public let error: Int
    public let total: Int

    enum CodingKeys: String, CodingKey {
        case allowed
        case shadowed
        case denied
        case needsAuth = "needs_auth"
        case error
        case total
    }

    public init(
        allowed: Int = 0,
        shadowed: Int = 0,
        denied: Int = 0,
        needsAuth: Int = 0,
        error: Int = 0,
        total: Int = 0
    ) {
        self.allowed = allowed
        self.shadowed = shadowed
        self.denied = denied
        self.needsAuth = needsAuth
        self.error = error
        self.total = total
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allowed = try c.decodeIfPresent(Int.self, forKey: .allowed) ?? 0
        shadowed = try c.decodeIfPresent(Int.self, forKey: .shadowed) ?? 0
        denied = try c.decodeIfPresent(Int.self, forKey: .denied) ?? 0
        needsAuth = try c.decodeIfPresent(Int.self, forKey: .needsAuth) ?? 0
        error = try c.decodeIfPresent(Int.self, forKey: .error) ?? 0
        total = try c.decodeIfPresent(Int.self, forKey: .total) ?? 0
    }
}

public struct HealthProviderSummary: Codable, Sendable, Equatable {
    public let provider: String
    public let status: String
    public let needsAuth: Bool
    public let savePending: Bool
    public let hasDiscoveryError: Bool

    enum CodingKeys: String, CodingKey {
        case provider
        case status
        case needsAuth = "needs_auth"
        case savePending = "save_pending"
        case hasDiscoveryError = "has_discovery_error"
    }

    public init(
        provider: String,
        status: String = "unknown",
        needsAuth: Bool = false,
        savePending: Bool = false,
        hasDiscoveryError: Bool = false
    ) {
        self.provider = provider
        self.status = status
        self.needsAuth = needsAuth
        self.savePending = savePending
        self.hasDiscoveryError = hasDiscoveryError
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "unknown"
        needsAuth = try c.decodeIfPresent(Bool.self, forKey: .needsAuth) ?? false
        savePending = try c.decodeIfPresent(Bool.self, forKey: .savePending) ?? false
        hasDiscoveryError = try c.decodeIfPresent(Bool.self, forKey: .hasDiscoveryError) ?? false
    }

    public var isCriticalAlert: Bool {
        needsAuth || status == "missing" || status == "revoked"
    }

    public var requiresAttention: Bool {
        isCriticalAlert || status == "expired" || status == "expiring_soon" || status == "error"
            || savePending || hasDiscoveryError
    }
}

/// `GET /health` reply. Two shapes are accepted (U3):
/// - v0.1.2 and later (minimal, T25): `{"ok":true,"version":"0.1.2","providers":1,"audit_ok":true}`.
///   It names no provider, so it cannot say which provider needs sign-in; the app takes that from
///   a periodic `/admin/overview` poll instead (see `BouncerAppModel.poll`).
/// - v0.1.1 and earlier: `{"status":"warning","version":"0.1.1","providers":[{...}]}`.
/// Unknown keys are ignored.
public struct HealthResponse: Codable, Sendable, Equatable {
    public let ok: Bool?
    public let status: String
    public let version: String?
    /// Number of configured providers (new shape), or the length of the list (old shape).
    public let providerCount: Int?
    public let auditOk: Bool?
    /// Per-provider detail; only the old reply shape carries it.
    public let providers: [HealthProviderSummary]
    /// True when the reply carried a per-provider list (old server), so it can set the alert level alone.
    public let carriesProviderDetail: Bool

    enum CodingKeys: String, CodingKey {
        case ok
        case status
        case version
        case providers
        case auditOk = "audit_ok"
    }

    public init(
        ok: Bool? = nil,
        status: String = "ok",
        version: String? = nil,
        providerCount: Int? = nil,
        auditOk: Bool? = nil,
        providers: [HealthProviderSummary] = [],
        carriesProviderDetail: Bool = false
    ) {
        self.ok = ok
        self.status = status
        self.version = version
        self.providerCount = providerCount ?? (carriesProviderDetail ? providers.count : nil)
        self.auditOk = auditOk
        self.providers = providers
        self.carriesProviderDetail = carriesProviderDetail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try? c.decodeIfPresent(Bool.self, forKey: .ok)
        version = try? c.decodeIfPresent(String.self, forKey: .version)
        auditOk = try? c.decodeIfPresent(Bool.self, forKey: .auditOk)
        if let list = try? c.decodeIfPresent([HealthProviderSummary].self, forKey: .providers) {
            providers = list
            providerCount = list.count
            carriesProviderDetail = true
        } else {
            providers = []
            carriesProviderDetail = false
            if let count = try? c.decodeIfPresent(Int.self, forKey: .providers) {
                providerCount = count
            } else if let number = try? c.decodeIfPresent(Double.self, forKey: .providers),
                      number.isFinite, number >= 0, number <= Double(Int32.max)
            {
                providerCount = Int(number)
            } else {
                providerCount = nil
            }
        }
        if let explicit = try? c.decodeIfPresent(String.self, forKey: .status) {
            status = explicit
        } else if ok == false || auditOk == false {
            status = "warning"
        } else {
            status = "ok"
        }
    }

    public var hasCriticalAlert: Bool {
        status == "needs_auth" || providers.contains(where: \.isCriticalAlert)
    }

    public var hasAttentionAlert: Bool {
        hasCriticalAlert || status == "warning" || ok == false || auditOk == false
            || providers.contains(where: \.requiresAttention)
    }
}

public struct OverviewResponse: Codable, Sendable, Equatable {
    public let serverTime: Double?
    public let overallStatus: String
    public let allowDynamicProviders: Bool
    public let configPath: String?
    public let tokenStoreBackend: String?
    public let providers: [ProviderOverview]
    public let grants: [GrantOverview]
    public let summary: AuditSummary

    public var activeGrants: [GrantOverview] {
        grants.filter(\.isActive)
    }

    public var hasAttentionAlert: Bool {
        providers.contains(where: \.requiresAttention)
    }

    public var hasCriticalAlert: Bool {
        providers.contains(where: \.isCriticalAlert)
    }

    enum CodingKeys: String, CodingKey {
        case serverTime = "server_time"
        case overallStatus = "overall_status"
        case allowDynamicProviders = "allow_dynamic_providers"
        case configPath = "config_path"
        case tokenStoreBackend = "token_store_backend"
        case providers
        case grants
        case summary
    }

    public init(
        serverTime: Double? = nil,
        overallStatus: String = "ok",
        allowDynamicProviders: Bool = true,
        configPath: String? = nil,
        tokenStoreBackend: String? = nil,
        providers: [ProviderOverview] = [],
        grants: [GrantOverview] = [],
        summary: AuditSummary = AuditSummary()
    ) {
        self.serverTime = serverTime
        self.overallStatus = overallStatus
        self.allowDynamicProviders = allowDynamicProviders
        self.configPath = configPath
        self.tokenStoreBackend = tokenStoreBackend
        self.providers = providers
        self.grants = grants
        self.summary = summary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serverTime = try c.decodeIfPresent(Double.self, forKey: .serverTime)
        overallStatus = try c.decodeIfPresent(String.self, forKey: .overallStatus) ?? "ok"
        allowDynamicProviders = try c.decodeIfPresent(Bool.self, forKey: .allowDynamicProviders) ?? false
        configPath = try c.decodeIfPresent(String.self, forKey: .configPath)
        tokenStoreBackend = try c.decodeIfPresent(String.self, forKey: .tokenStoreBackend)
        providers = try c.decodeIfPresent([ProviderOverview].self, forKey: .providers) ?? []
        grants = try c.decodeIfPresent([GrantOverview].self, forKey: .grants) ?? []
        summary = try c.decodeIfPresent(AuditSummary.self, forKey: .summary) ?? AuditSummary()
    }
}

public struct RefreshProviderResponse: Codable, Sendable, Equatable {
    public let refreshed: Bool
    public let provider: String
    public let owner: String?
    public let status: String
    public let expiresInSeconds: Double?
    public let refreshCount: Int
    public let hasRefreshToken: Bool
    public let canRefresh: Bool
    public let lastRefreshedAt: Double?
    public let savePending: Bool
    public let saveError: String?

    enum CodingKeys: String, CodingKey {
        case refreshed
        case provider
        case owner
        case status
        case expiresInSeconds = "expires_in_seconds"
        case refreshCount = "refresh_count"
        case hasRefreshToken = "has_refresh_token"
        case canRefresh = "can_refresh"
        case lastRefreshedAt = "last_refreshed_at"
        case savePending = "save_pending"
        case saveError = "save_error"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        refreshed = try c.decodeIfPresent(Bool.self, forKey: .refreshed) ?? false
        provider = try c.decode(String.self, forKey: .provider)
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "unknown"
        expiresInSeconds = try c.decodeIfPresent(Double.self, forKey: .expiresInSeconds)
        refreshCount = try c.decodeIfPresent(Int.self, forKey: .refreshCount) ?? 0
        hasRefreshToken = try c.decodeIfPresent(Bool.self, forKey: .hasRefreshToken) ?? false
        canRefresh = try c.decodeIfPresent(Bool.self, forKey: .canRefresh) ?? false
        lastRefreshedAt = try c.decodeIfPresent(Double.self, forKey: .lastRefreshedAt)
        savePending = try c.decodeIfPresent(Bool.self, forKey: .savePending) ?? false
        saveError = try c.decodeIfPresent(String.self, forKey: .saveError)
    }
}

public struct LoginCodeResponse: Codable, Sendable, Equatable {
    public let code: String
    public let loginUrl: String
    public let expiresInSeconds: Int?

    enum CodingKeys: String, CodingKey {
        case code
        case loginUrl = "login_url"
        case expiresInSeconds = "expires_in_seconds"
    }
}

public struct APIErrorBody: Codable, Sendable, Equatable {
    public let error: String?
    public let needsAuth: Bool?
    public let loginUrl: String?
    public let hint: String?

    enum CodingKeys: String, CodingKey {
        case error
        case needsAuth = "needs_auth"
        case loginUrl = "login_url"
        case hint
    }
}

public enum BouncerAPIError: Error, LocalizedError, Sendable, Equatable {
    case httpError(statusCode: Int, message: String)
    case decodingError(String)

    public var errorDescription: String? {
        switch self {
        case .httpError(let code, let message):
            return "bouncer API error (HTTP \(code)): \(message)"
        case .decodingError(let detail):
            return "Failed to decode bouncer response: \(detail)"
        }
    }
}

public enum BouncerFormatting {
    public static func expiryCountdown(seconds: Double?) -> String? {
        guard let seconds else { return nil }
        if seconds <= 0 {
            return "expired"
        }
        if seconds < 60 {
            return "<1m"
        }
        let totalMinutes = Int(seconds / 60)
        if totalMinutes < 60 {
            return "\(totalMinutes)m"
        }
        let totalHours = Int(seconds / 3600)
        if totalHours < 48 {
            return "\(totalHours)h"
        }
        let totalDays = Int(seconds / 86400)
        return "\(totalDays)d"
    }

    /// Shortens absolute file paths in a server message to their last component
    /// (`/long/scratch/dir/grants.json` -> `grants.json`), so the part of an error that says what to do
    /// still fits the 160-character banner. The full text stays in the server's own log.
    public static func shorteningPaths(_ message: String) -> String {
        var out = ""
        out.reserveCapacity(message.count)
        var token = ""
        func flush() {
            if token.hasPrefix("/"), token.dropFirst().contains("/") {
                let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)'\""))
                let suffix = token.dropFirst(trimmed.count)
                let last = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
                out += last + suffix
            } else {
                out += token
            }
            token = ""
        }
        for ch in message {
            if ch == " " || ch == "'" || ch == "\"" || ch == "(" {
                flush()
                out.append(ch)
            } else {
                token.append(ch)
            }
        }
        flush()
        return out
    }

    public static func pathSegmentEncoded(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

public struct BouncerAPI: Sendable {
    public let client: UnixSocketHTTPClient

    public init(client: UnixSocketHTTPClient = UnixSocketHTTPClient()) {
        self.client = client
    }

    public init(socketPath: String, timeoutSeconds: TimeInterval = 8.0) {
        self.client = UnixSocketHTTPClient(socketPath: socketPath, timeoutSeconds: timeoutSeconds)
    }

    public var socketPath: String {
        client.socketPath
    }

    public func fetchHealth() async throws -> HealthResponse {
        let response = try await client.send(method: "GET", path: "/health")
        return try decodeJSON(HealthResponse.self, from: response)
    }

    public func fetchOverview() async throws -> OverviewResponse {
        let response = try await client.send(method: "GET", path: "/admin/overview")
        return try decodeJSON(OverviewResponse.self, from: response)
    }

    public func updateGrantMode(grantID: String, mode: GrantMode) async throws -> GrantOverview {
        let encodedID = BouncerFormatting.pathSegmentEncoded(grantID)
        let payload = try JSONEncoder().encode(["mode": mode.rawValue])
        let response = try await client.send(
            method: "PATCH",
            path: "/admin/grants/\(encodedID)",
            headers: ["Content-Type": "application/json"],
            body: payload
        )
        return try decodeJSON(GrantOverview.self, from: response)
    }

    public func refreshProvider(name: String, owner: String? = nil) async throws -> RefreshProviderResponse {
        let encodedName = BouncerFormatting.pathSegmentEncoded(name)
        var bodyDict: [String: String] = [:]
        if let owner, !owner.isEmpty {
            bodyDict["owner"] = owner
        }
        let payload = try JSONEncoder().encode(bodyDict)
        let response = try await client.send(
            method: "POST",
            path: "/admin/providers/\(encodedName)/refresh",
            headers: ["Content-Type": "application/json"],
            body: payload
        )
        return try decodeJSON(RefreshProviderResponse.self, from: response)
    }

    public func mintUILoginCode() async throws -> LoginCodeResponse {
        let payload = Data("{}".utf8)
        let response = try await client.send(
            method: "POST",
            path: "/admin/ui/login-code",
            headers: ["Content-Type": "application/json"],
            body: payload
        )
        return try decodeJSON(LoginCodeResponse.self, from: response)
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from response: UnixHTTPResponse) throws -> T {
        guard (200..<300).contains(response.statusCode) else {
            if let errorBody = try? JSONDecoder().decode(APIErrorBody.self, from: response.body),
               let msg = errorBody.error, !msg.isEmpty
            {
                throw BouncerAPIError.httpError(
                    statusCode: response.statusCode,
                    message: BouncerFormatting.shorteningPaths(msg)
                )
            }
            let fallback = String(data: response.body, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let message = (fallback?.isEmpty == false) ? fallback! : response.reasonPhrase
            throw BouncerAPIError.httpError(statusCode: response.statusCode, message: message)
        }

        do {
            return try JSONDecoder().decode(type, from: response.body)
        } catch {
            throw BouncerAPIError.decodingError(error.localizedDescription)
        }
    }
}
