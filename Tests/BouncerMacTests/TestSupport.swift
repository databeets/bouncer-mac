import Darwin
import Foundation
import Testing

@testable import BouncerMac

/// Loads a raw HTTP reply captured from a real bouncer server (see `Fixtures/captured/README.md`).
enum CapturedReply {
    /// Fixture sets: `captured` = server a7b16f7 (v0.1.2) plus v0.1.1 `/health`;
    /// `captured-r4` = the merged server 8afac9c.
    static let sets = ["captured", "captured-r4"]

    static func raw(_ name: String, set: String = "captured") throws -> Data {
        guard let dir = Bundle.module.url(forResource: "Fixtures", withExtension: nil) else {
            throw NSError(domain: "CapturedReply", code: 1, userInfo: [NSLocalizedDescriptionKey: "Fixtures missing"])
        }
        return try Data(contentsOf: dir.appendingPathComponent("\(set)/\(name).http"))
    }

    /// The captured reply parsed by the app's own HTTP parser.
    static func response(_ name: String, set: String = "captured") throws -> UnixHTTPResponse {
        try UnixSocketHTTPClient.parseHTTPResponse(raw(name, set: set))
    }

    static func body(_ name: String, set: String = "captured") throws -> Data {
        try response(name, set: set).body
    }
}

/// Thread-safe box for test state shared with server handler threads.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value

    init(_ value: Value) {
        _value = value
    }

    var value: Value {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }

    func mutate<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&_value) }
    }
}

/// A Unix-socket server for tests that reads one full HTTP request (headers plus `Content-Length` body)
/// per connection and answers with the raw bytes the handler returns (for example a captured reply).
/// The socket lives in a fresh 0700 folder under /private/tmp so it passes the app's socket checks.
final class ReplayUnixServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let body: Data
    }

    let directoryPath: String
    let socketPath: String
    private let listenFD: Int32
    private let respond: @Sendable (Int32, Request) -> Void
    private let queue = DispatchQueue(label: "bouncer.tests.replay", attributes: .concurrent)
    private let state = Locked<(requests: [Request], stopped: Bool)>(([], false))

    var requests: [Request] { state.value.requests }
    var paths: [String] { requests.map(\.path) }

    convenience init(handler: @escaping @Sendable (Request) -> Data) throws {
        try self.init(respond: { c, req in _ = Self.sendAll(c, handler(req)) })
    }

    /// Reads the request, then hands the open connection to `raw` (which may hold it open).
    convenience init(raw: @escaping @Sendable (Int32) -> Void) throws {
        try self.init(respond: { c, _ in raw(c) })
    }

    private init(respond: @escaping @Sendable (Int32, Request) -> Void) throws {
        let dir = "/private/tmp/bnr-\(UUID().uuidString.prefix(8).lowercased())"
        guard Darwin.mkdir(dir, 0o700) == 0, Darwin.chmod(dir, 0o700) == 0 else {
            throw NSError(domain: "ReplayUnixServer", code: Int(errno))
        }
        let path = "\(dir)/b.sock"
        directoryPath = dir
        socketPath = path
        self.respond = respond

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            _ = Darwin.rmdir(dir)
            throw NSError(domain: "ReplayUnixServer", code: Int(errno))
        }
        listenFD = fd
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() { raw[i] = b }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0, Darwin.chmod(path, 0o600) == 0, Darwin.listen(fd, 16) == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(path)
            _ = Darwin.rmdir(dir)
            throw NSError(domain: "ReplayUnixServer", code: Int(errno))
        }
        queue.async { [weak self] in self?.acceptLoop() }
    }

    deinit { stop() }

    func stop() {
        let already = state.mutate { s -> Bool in
            defer { s.stopped = true }
            return s.stopped
        }
        if already { return }
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        _ = Darwin.close(listenFD)
        _ = Darwin.unlink(socketPath)
        _ = Darwin.rmdir(directoryPath)
    }

    private func acceptLoop() {
        while !state.value.stopped {
            let c = Darwin.accept(listenFD, nil, nil)
            if c < 0 {
                if errno == EINTR { continue }
                break
            }
            queue.async { [self] in
                defer { _ = Darwin.close(c) }
                var noSig: Int32 = 1
                _ = setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(4))
                guard let req = Self.readRequest(c) else { return }
                state.mutate { $0.requests.append(req) }
                respond(c, req)
            }
        }
    }

    static func readRequest(_ c: Int32) -> Request? {
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let sep = Data("\r\n\r\n".utf8)
        while true {
            let n = Darwin.recv(c, &buf, buf.count, 0)
            if n <= 0 { return nil }
            raw.append(contentsOf: buf[0..<n])
            guard let end = raw.range(of: sep) else { continue }
            let head = String(decoding: raw[raw.startIndex..<end.lowerBound], as: UTF8.self)
            var length = 0
            for line in head.components(separatedBy: "\r\n").dropFirst() {
                let parts = line.split(separator: ":", maxSplits: 1)
                if parts.count == 2, parts[0].lowercased() == "content-length" {
                    length = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
                }
            }
            if raw.distance(from: end.upperBound, to: raw.endIndex) < length { continue }
            let first = head.components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
            return Request(
                method: first.count > 0 ? String(first[0]) : "",
                path: first.count > 1 ? String(first[1]) : "",
                body: Data(raw[end.upperBound...].prefix(length))
            )
        }
    }

    @discardableResult
    static func sendAll(_ c: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var off = 0
            while off < raw.count {
                let n = Darwin.send(c, base.advanced(by: off), raw.count - off, 0)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    static func json(_ body: String, status: String = "200 OK") -> Data {
        let b = Data(body.utf8)
        var d = Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(b.count)\r\nConnection: close\r\n\r\n".utf8)
        d.append(b)
        return d
    }
}

/// A scratch folder under /private/tmp, removed by `remove()`.
struct ScratchDir {
    let path: String

    init(_ prefix: String = "bnt") throws {
        path = "/private/tmp/\(prefix)-\(UUID().uuidString.prefix(8).lowercased())"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}
