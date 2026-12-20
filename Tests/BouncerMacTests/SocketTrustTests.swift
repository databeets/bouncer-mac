import Darwin
import Foundation
import Testing

@testable import BouncerMac

/// Socket owner and peer-uid checks (T11), driven by injected uid lookups so a mismatch can be
/// simulated without a second account (section 6).
@Suite("Socket trust (section 6)")
struct SocketTrustTests {
    private static func okServer() throws -> ReplayUnixServer {
        try ReplayUnixServer { _ in (try? CapturedReply.raw("healthy_health")) ?? Data() }
    }

    private static func expectUntrusted(
        _ client: UnixSocketHTTPClient,
        containing needle: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            _ = try await client.send(method: "GET", path: "/health")
            Issue.record("expected untrustedSocket containing \(needle)", sourceLocation: sourceLocation)
        } catch let UnixSocketHTTPError.untrustedSocket(detail) {
            #expect(detail.contains(needle), "got: \(detail)", sourceLocation: sourceLocation)
        } catch {
            Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
        }
    }

    @Test("Section 6: a socket owned by another user is refused before connecting")
    func socketOwnerMismatch() async throws {
        let server = try Self.okServer()
        defer { server.stop() }
        let other = Darwin.geteuid() &+ 4242
        let client = UnixSocketHTTPClient(
            socketPath: server.socketPath,
            timeoutSeconds: 2,
            identity: SocketIdentity(currentUID: { other }, peerUID: SocketIdentity.system.peerUID)
        )
        await Self.expectUntrusted(client, containing: "Socket owner UID \(Darwin.geteuid()) does not match current user \(other)")
        #expect(server.requests.isEmpty, "the client connected and sent a request")
    }

    @Test("Section 6: a peer process running as another user is refused after connecting")
    func peerUIDMismatch() async throws {
        let server = try Self.okServer()
        defer { server.stop() }
        let other = Darwin.geteuid() &+ 4242
        let client = UnixSocketHTTPClient(
            socketPath: server.socketPath,
            timeoutSeconds: 2,
            identity: SocketIdentity(currentUID: { Darwin.geteuid() }, peerUID: { _ in other })
        )
        await Self.expectUntrusted(client, containing: "Socket peer UID \(other) does not match current user")
    }

    @Test("Section 6: an unknown peer identity is refused")
    func peerUIDUnknown() async throws {
        let server = try Self.okServer()
        defer { server.stop() }
        let client = UnixSocketHTTPClient(
            socketPath: server.socketPath,
            timeoutSeconds: 2,
            identity: SocketIdentity(currentUID: { Darwin.geteuid() }, peerUID: { _ in errno = EINVAL; return nil })
        )
        await Self.expectUntrusted(client, containing: "Could not verify socket peer identity")
    }

    @Test("The real identity checks accept our own socket, with the server's 0600 lock file beside it")
    func ownSocketWithLockFileAccepted() async throws {
        let server = try Self.okServer()
        defer { server.stop() }
        let lock = "\(server.socketPath).lock"
        #expect(FileManager.default.createFile(atPath: lock, contents: Data(), attributes: [.posixPermissions: 0o600]))
        defer { _ = Darwin.unlink(lock) }
        let response = try await UnixSocketHTTPClient(socketPath: server.socketPath, timeoutSeconds: 2)
            .send(method: "GET", path: "/health")
        #expect(response.statusCode == 200)
    }
}
