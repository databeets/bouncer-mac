import Foundation
import Testing

@testable import BouncerMac

/// Every error reply the app can meet must end up as a cleaned, readable banner: never a decoding
/// failure and never a silent no-op (U3 follow-up against the merged server 8afac9c).
@Suite("Error replies shown to the owner", .serialized)
struct ErrorDisplayTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let label: String
        let raw: @Sendable () throws -> Data
        let status: Int
        /// Text the banner must contain.
        let mustShow: [String]
        var testDescription: String { label }
    }

    static func captured(_ name: String, _ set: String, _ status: Int, _ mustShow: [String]) -> Case {
        Case(label: "\(set)/\(name)", raw: { try CapturedReply.raw(name, set: set) }, status: status, mustShow: mustShow)
    }

    static func synthetic(_ label: String, status: String, body: String, _ mustShow: [String]) -> Case {
        Case(label: label, raw: { ReplayUnixServer.json(body, status: status) },
             status: Int(status.prefix(3))!, mustShow: mustShow)
    }

    static let cases: [Case] = [
        captured("needsauth_refresh_error", "captured", 401, ["No credentials configured for 'demo'."]),
        captured("needsauth_refresh_error", "captured-r4", 401, ["No credentials configured for 'demo'."]),
        captured("needsauth_patch_invisible_400", "captured-r4", 400, ["contains invisible or direction-changing character U+200B"]),
        captured("needsauth_patch_bad_mode_400", "captured-r4", 400, ["mode must be 'readonly', 'shadow', or 'live'"]),
        captured("needsauth_patch_missing_404", "captured-r4", 404, ["grant not found"]),
        captured("needsauth_patch_locked_500", "captured-r4", 500, ["grants.json is locked by another process", "try again"]),
        // Server texts from 8afac9c that could not be captured reliably (copied from server.py).
        synthetic("address-bound 401", status: "401 Unauthorized",
                  body: #"{"error":"Stored credential for 'linear' is bound to a different address; sign in again.","needs_auth":true,"login_url":"","hint":"bouncer auth login linear"}"#,
                  ["bound to a different address; sign in again"]),
        synthetic("refresh wait 502", status: "502 Bad Gateway",
                  body: #"{"error":"Timed out waiting for the refresh of 'linear' in progress."}"#,
                  ["Timed out waiting for the refresh of 'linear' in progress."]),
        synthetic("revoke 500", status: "500 Internal Server Error",
                  body: #"{"error":"grant store error: disk full","revoked_in_memory":true}"#,
                  ["grant store error: disk full"]),
        synthetic("busy 429", status: "429 Too Many Requests",
                  body: #"{"error":"too many calls in flight for this grant (limit 8)"}"#, ["limit 8"]),
        synthetic("conflict 409", status: "409 Conflict", body: #"{"error":"provider 'x' already exists"}"#, ["already exists"]),
        synthetic("hidden characters in message", status: "400 Bad Request",
                  body: #"{"error":"bad\u202e name\u2028here\u0007"}"#, ["bad namehere"]),
        synthetic("error is not a string", status: "500 Internal Server Error",
                  body: #"{"error":{"code":7},"detail":"x"}"#, ["HTTP 500"]),
    ]

    private static func assertReadable(_ banner: String?, _ c: Case, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let banner else {
            Issue.record("\(c.label): no banner (silent no-op)", sourceLocation: sourceLocation)
            return
        }
        #expect(!banner.contains("decode"), "\(c.label): \(banner)", sourceLocation: sourceLocation)
        #expect(banner.contains("HTTP \(c.status)"), "\(c.label): \(banner)", sourceLocation: sourceLocation)
        for needle in c.mustShow {
            #expect(banner.contains(needle), "\(c.label): banner lacks \"\(needle)\": \(banner)", sourceLocation: sourceLocation)
        }
        #expect(banner.unicodeScalars.allSatisfy { !isHiddenDisplayScalar($0) }, "\(c.label)", sourceLocation: sourceLocation)
        #expect(banner.count <= 160, sourceLocation: sourceLocation)
    }

    @Test("A failed mode change shows the server's error", arguments: cases)
    @MainActor
    func patchErrorBanner(_ c: Case) async throws {
        let errorReply = try c.raw()
        let server = try ReplayUnixServer { req in
            if req.method == "PATCH" { return errorReply }
            return (try? CapturedReply.raw("healthy_overview", set: "captured-r4")) ?? Data()
        }
        defer { server.stop() }
        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 3),
            homeDirectory: "/private/tmp/bouncer-nonexistent-home",
            serviceManager: ServiceManagerKind.none,
            openURLHandler: { _ in false }
        )
        await model.refresh()
        let grant = try #require(model.overview?.grants.first { $0.mode != .shadow })
        await model.updateGrantMode(grant: grant, to: .shadow)
        Self.assertReadable(model.errorBanner, c)
        #expect(model.overview?.grants.first { $0.grantId == grant.grantId }?.mode == grant.mode)
    }

    @Test("A failed provider refresh shows the server's error", arguments: cases)
    @MainActor
    func refreshErrorBanner(_ c: Case) async throws {
        let errorReply = try c.raw()
        let server = try ReplayUnixServer { req in
            if req.method == "POST" { return errorReply }
            return (try? CapturedReply.raw("healthy_overview", set: "captured-r4")) ?? Data()
        }
        defer { server.stop() }
        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 3),
            homeDirectory: "/private/tmp/bouncer-nonexistent-home",
            serviceManager: ServiceManagerKind.none,
            openURLHandler: { _ in false }
        )
        await model.refresh()
        let provider = try #require(model.providers.first)
        await model.refreshProvider(provider)
        Self.assertReadable(model.errorBanner, c)
        #expect(model.statusBanner == nil)
    }

    @Test("Opening the Web UI shows the server's error when no login code is minted", arguments: cases)
    @MainActor
    func loginErrorBanner(_ c: Case) async throws {
        let errorReply = try c.raw()
        let server = try ReplayUnixServer { _ in errorReply }
        defer { server.stop() }
        var opened = 0
        let model = BouncerAppModel(
            api: BouncerAPI(socketPath: server.socketPath, timeoutSeconds: 3),
            homeDirectory: "/private/tmp/bouncer-nonexistent-home",
            serviceManager: ServiceManagerKind.none,
            openURLHandler: { _ in opened += 1; return true }
        )
        await model.openWebUI()
        Self.assertReadable(model.errorBanner, c)
        #expect(opened == 0)
    }

    @Test("Absolute paths in server messages shrink to their last component; URLs are left alone")
    func shorteningPaths() {
        #expect(BouncerFormatting.shorteningPaths("grants file /a/b/c/grants.json is locked; try again")
                == "grants file grants.json is locked; try again")
        #expect(BouncerFormatting.shorteningPaths("cannot read '/x/y/bouncer.toml'.") == "cannot read 'bouncer.toml'.")
        #expect(BouncerFormatting.shorteningPaths("bound to http://127.0.0.1:9/mcp now") == "bound to http://127.0.0.1:9/mcp now")
        #expect(BouncerFormatting.shorteningPaths("No credentials configured for 'demo'.") == "No credentials configured for 'demo'.")
        #expect(BouncerFormatting.shorteningPaths("path / alone") == "path / alone")
    }
}
