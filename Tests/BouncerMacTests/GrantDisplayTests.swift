import Foundation
import Testing

@testable import BouncerMac

@Suite("Grant display (U15)")
struct GrantDisplayTests {
    @Test("U15: live-capable effective modes from the real server are red with a clear label and full tooltip")
    func liveCapableBadges() throws {
        let overview = try JSONDecoder().decode(OverviewResponse.self, from: CapturedReply.body("needsauth_overview"))
        let byName = Dictionary(uniqueKeysWithValues: overview.grants.map { ($0.displayName, $0) })

        let roGrant = try #require(byName["ro-with-live-rule"])
        let catchGrant = try #require(byName["ro-catchall-live"])
        let shadowGrant = try #require(byName["plain-shadow"])
        let roLive = try #require(EffectiveModeBadge(grant: roGrant))
        #expect(roLive.isLiveCapable)
        #expect(roLive.label == "eff: read-only + live rules")
        #expect(roLive.tooltip.contains("readonly (+live rules)"))

        let catchAll = try #require(EffectiveModeBadge(grant: catchGrant))
        #expect(catchAll.isLiveCapable)
        #expect(catchAll.label == "eff: Live")

        // plain-shadow: effective == mode, no badge
        #expect(EffectiveModeBadge(grant: shadowGrant) == nil)

        let patched = try JSONDecoder().decode(GrantOverview.self, from: CapturedReply.body("needsauth_patch_grant"))
        let shadowLive = try #require(EffectiveModeBadge(grant: patched))
        #expect(shadowLive.isLiveCapable)
        #expect(shadowLive.label == "eff: shadow + live rules")
        #expect(shadowLive.tooltip.contains("shadow (+live rules)"))
    }

    @Test("U15: isLiveCapable for known and unknown effective modes")
    func liveCapableClassification() {
        #expect(GrantMode.live.isLiveCapable)
        #expect(!GrantMode.readonly.isLiveCapable)
        #expect(!GrantMode.shadow.isLiveCapable)
        #expect(GrantMode(rawValue: "readonly (+live rules)").isLiveCapable)
        #expect(GrantMode(rawValue: "SHADOW (+LIVE RULES)").isLiveCapable)
        #expect(GrantMode(rawValue: "future (+live rules)").effectiveLabel == "future + live rules")
        #expect(!GrantMode(rawValue: "future_custom_mode").isLiveCapable)
        let unknown = GrantOverview(grantId: "g", mode: .readonly, effectiveMode: GrantMode(rawValue: "deny"))
        let badge = EffectiveModeBadge(grant: unknown)
        #expect(badge?.isLiveCapable == false)
        #expect(badge?.label == "eff: deny")
    }

    private static let hostile = "ok\u{202E}evil\u{2028}x\u{E0041}\u{200B}\u{0007}" + String(repeating: "W", count: 500)

    private static func assertClean(_ text: String?, max: Int, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let text else { return }
        let hidden = text.unicodeScalars.filter { isHiddenDisplayScalar($0) && $0 != "\n" }
        #expect(hidden.isEmpty, "\(label) shows hidden characters", sourceLocation: sourceLocation)
        #expect(text.count <= max, "\(label) is \(text.count) characters", sourceLocation: sourceLocation)
    }

    @Test("Section 6: every grant-row string the view shows is cleaned and capped")
    func grantRowTextIsClean() {
        for variant in 0..<3 {
            let grant = GrantOverview(
                grantId: "g",
                name: Self.hostile,
                lane: variant == 1 ? Self.hostile : nil,
                allowedProviders: variant == 2 ? [Self.hostile, Self.hostile] : [],
                mode: GrantMode(rawValue: Self.hostile),
                effectiveMode: GrantMode(rawValue: Self.hostile + " (+live rules)"),
                lastSeenClient: variant == 0 ? Self.hostile : nil
            )
            let text = GrantRowText(grant: grant)
            Self.assertClean(text.title, max: 60, "title")
            #expect(text.title.hasPrefix("okevil"))
            Self.assertClean(text.subtitle, max: 48 + 20, "subtitle")
            #expect(text.subtitle != nil)
            Self.assertClean(text.unknownModeLabel, max: 18, "mode label")
            Self.assertClean(text.unknownModeHelp, max: 100, "mode help")
            let badge = EffectiveModeBadge(grant: grant)
            Self.assertClean(badge?.label, max: 40, "badge label")
            Self.assertClean(badge?.tooltip, max: 220, "badge tooltip")
            #expect(badge?.isLiveCapable == true)
        }
    }

    @Test("Section 6: every provider-row string the view shows is cleaned and capped")
    func providerRowTextIsClean() {
        let provider = ProviderOverview(
            provider: Self.hostile,
            status: Self.hostile,
            reason: Self.hostile,
            savePending: true,
            saveError: Self.hostile,
            discoveryError: Self.hostile,
            tools: ToolCounts(total: 3, readOnly: 2, write: 1)
        )
        let text = ProviderRowText(provider: provider)
        Self.assertClean(text.name, max: 60, "name")
        Self.assertClean(text.expiryLabel, max: 24, "expiry label")
        Self.assertClean(text.saveHelp, max: 120, "save help")
        Self.assertClean(text.discoveryHelp, max: 140, "discovery help")
        Self.assertClean(text.refreshHelp, max: 90, "refresh help")
        for line in text.tooltip.split(separator: "\n") {
            Self.assertClean(String(line), max: 140, "tooltip line")
        }
        #expect(text.tooltip.split(separator: "\n").count == 5)

        let needsAuth = ProviderRowText(provider: ProviderOverview(provider: "demo", status: "missing", needsAuth: true))
        #expect(needsAuth.expiryLabel == "needs auth")
    }
}
