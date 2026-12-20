import Darwin
import Foundation
import Testing

@testable import BouncerMac

private func secondsSince(_ start: ContinuousClock.Instant) -> Double {
    let (s, a) = start.duration(to: .now).components
    return Double(s) + Double(a) / 1e18
}

@Suite("HTTP client hardening (U15)")
struct HTTPClientHardeningTests {
    @Test("U15: chunk size 7fffffffffffffff after a non-empty chunk is refused, not an overflow trap")
    func chunkSizeOverflowRefused() {
        let raw = Data(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nA\r\n7fffffffffffffff\r\nB\r\n0\r\n\r\n".utf8
        )
        do {
            _ = try UnixSocketHTTPClient.parseHTTPResponse(raw)
            Issue.record("an oversized chunk must be refused")
        } catch let error as UnixSocketHTTPError {
            #expect(error == .malformedResponse("Response body exceeds 2 MiB limit"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    /// Raw server for hostile-peer cases: reads the request, then runs `respond` on the connection.
    private static func rawServer(_ respond: @escaping @Sendable (Int32) -> Void) throws -> ReplayUnixServer {
        try ReplayUnixServer(raw: respond)
    }

    private static func send(_ server: ReplayUnixServer, timeout: Double) async -> (Result<UnixHTTPResponse, Error>, Double) {
        let client = UnixSocketHTTPClient(socketPath: server.socketPath, timeoutSeconds: timeout)
        let start = ContinuousClock.now
        do {
            let r = try await client.send(method: "GET", path: "/admin/overview")
            return (.success(r), secondsSince(start))
        } catch {
            return (.failure(error), secondsSince(start))
        }
    }

    @Test("U15: a complete Content-Length response is returned even if the peer keeps the connection open")
    func contentLengthCompleteWhilePeerHolds() async throws {
        let server = try Self.rawServer { c in
            ReplayUnixServer.sendAll(c, Data("HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\n{\"ok\":true}".utf8))
            usleep(3_000_000)
        }
        defer { server.stop() }
        let (result, elapsed) = await Self.send(server, timeout: 2.5)
        let response = try result.get()
        #expect(response.statusCode == 200)
        #expect(String(decoding: response.body, as: UTF8.self) == #"{"ok":true}"#)
        #expect(elapsed < 1.5, "took \(elapsed)s: the client waited for the peer to close")
    }

    @Test("U15: a complete chunked response is returned even if the peer keeps the connection open")
    func chunkedCompleteWhilePeerHolds() async throws {
        let server = try Self.rawServer { c in
            ReplayUnixServer.sendAll(
                c,
                Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n{\"a\"\r\n3\r\n:1}\r\n0\r\n\r\n".utf8)
            )
            usleep(3_000_000)
        }
        defer { server.stop() }
        let (result, elapsed) = await Self.send(server, timeout: 2.5)
        let response = try result.get()
        #expect(String(decoding: response.body, as: UTF8.self) == #"{"a":1}"#)
        #expect(elapsed < 1.5, "took \(elapsed)s: the client waited for the peer to close")
    }

    @Test("U15: the read loop itself refuses a body over 2 MiB without Content-Length (peer keeps it open)")
    func readLoopCapsBodyWithoutContentLength() async throws {
        let server = try Self.rawServer { c in
            guard ReplayUnixServer.sendAll(c, Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n".utf8)) else { return }
            // 1 KiB over the body cap but well under the overall wire backstop (cap + 64 KiB), so only
            // the body cap inside the read loop can stop it before the peer closes.
            let body = Data(repeating: 0x41, count: UnixSocketHTTPClient.maxResponseBytes + 1024)
            guard ReplayUnixServer.sendAll(c, body) else { return }
            usleep(3_000_000)
        }
        defer { server.stop() }
        let (result, elapsed) = await Self.send(server, timeout: 2.5)
        switch result {
        case .success:
            Issue.record("an over-long body must be refused")
        case .failure(let error):
            #expect(error as? UnixSocketHTTPError == .malformedResponse("Response body exceeds 2 MiB limit"))
        }
        #expect(elapsed < 1.5, "took \(elapsed)s: the cap was not enforced inside the read loop")
    }

    @Test("U15: endless headers without a terminator are refused inside the read loop")
    func readLoopCapsHeaders() async throws {
        let server = try Self.rawServer { c in
            var d = Data("HTTP/1.1 200 OK\r\nX-Pad: ".utf8)
            d.append(Data(repeating: 0x41, count: 200 * 1024))
            ReplayUnixServer.sendAll(c, d)
            usleep(3_000_000)
        }
        defer { server.stop() }
        let (result, elapsed) = await Self.send(server, timeout: 2.5)
        if case .failure(let error) = result {
            #expect(error as? UnixSocketHTTPError == .malformedResponse("HTTP response headers exceed limit"))
        } else {
            Issue.record("endless headers must be refused")
        }
        #expect(elapsed < 1.5)
    }

    @Test("U15: conflicting Content-Length headers are refused")
    func conflictingContentLength() {
        let raw = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 9\r\n\r\n{}garbage".utf8)
        #expect(throws: UnixSocketHTTPError.malformedResponse("Invalid Content-Length: 2, 9")) {
            _ = try UnixSocketHTTPClient.parseHTTPResponse(raw)
        }
        let same = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}".utf8)
        #expect((try? UnixSocketHTTPClient.parseHTTPResponse(same))?.body == Data("{}".utf8))
    }
}

