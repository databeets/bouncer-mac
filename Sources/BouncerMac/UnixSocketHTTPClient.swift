import Darwin
import Foundation

public struct UnixHTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let reasonPhrase: String
    public let headers: [String: String]
    public let body: Data

    public init(
        statusCode: Int,
        reasonPhrase: String,
        headers: [String: String],
        body: Data
    ) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

public enum UnixSocketHTTPError: Error, LocalizedError, Sendable, Equatable {
    case invalidSocketPath(String)
    case socketNotFound(String)
    case untrustedSocket(String)
    case connectionRefused(String)
    case timeout
    case ioError(operation: String, errnoCode: Int32, message: String)
    case malformedResponse(String)

    public var isOffline: Bool {
        switch self {
        case .socketNotFound, .connectionRefused:
            return true
        case .invalidSocketPath, .untrustedSocket, .timeout, .ioError, .malformedResponse:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidSocketPath(let path):
            return "Invalid Unix socket path: \(path)"
        case .socketNotFound(let path):
            return "bouncer socket not found at \(path)"
        case .untrustedSocket(let detail):
            return "Refused untrusted bouncer socket: \(detail)"
        case .connectionRefused(let path):
            return "bouncer is not accepting connections at \(path)"
        case .timeout:
            return "Timed out waiting for bouncer response"
        case .ioError(let op, let code, let message):
            return "Socket \(op) failed (errno \(code)): \(message)"
        case .malformedResponse(let detail):
            return "Malformed HTTP response from bouncer: \(detail)"
        }
    }
}

/// The user-id lookups behind the socket trust checks (T11). `system` uses `geteuid()` and
/// `getpeereid()`; tests inject other values to simulate a socket or peer owned by another user.
public struct SocketIdentity: Sendable {
    public let currentUID: @Sendable () -> uid_t
    /// The connected peer's uid, or `nil` (with `errno` set) when it cannot be determined.
    public let peerUID: @Sendable (Int32) -> uid_t?

    public init(
        currentUID: @escaping @Sendable () -> uid_t,
        peerUID: @escaping @Sendable (Int32) -> uid_t?
    ) {
        self.currentUID = currentUID
        self.peerUID = peerUID
    }

    public static let system = SocketIdentity(
        currentUID: { Darwin.geteuid() },
        peerUID: { fd in
            var uid: uid_t = 0
            var gid: gid_t = 0
            return Darwin.getpeereid(fd, &uid, &gid) == 0 ? uid : nil
        }
    )
}

public struct UnixSocketHTTPClient: Sendable {
    public let socketPath: String
    public let timeoutSeconds: TimeInterval
    public let identity: SocketIdentity

    private static let ioQueue = DispatchQueue(
        label: "xyz.databeets.bouncer.unix-http",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public static let maxResponseBytes = 2 * 1024 * 1024
    private static let maxHeaderBytes = 64 * 1024
    private static let maxConfigBytes = 256 * 1024

    public init(
        socketPath: String = UnixSocketHTTPClient.defaultSocketPath(),
        timeoutSeconds: TimeInterval = 8.0,
        identity: SocketIdentity = .system
    ) {
        self.socketPath = Self.expandTilde(socketPath)
        self.timeoutSeconds = max(0.1, timeoutSeconds)
        self.identity = identity
    }

    /// The default `bouncer.toml` location, `~/.config/databeets/bouncer.toml`.
    ///
    /// The app deliberately ignores `BOUNCER_CONFIG`, `BOUNCER_SOCKET` and the `XDG_*` variables in its
    /// own environment (G6, U15): a copy started with a crafted environment (`open -n --env ...`) must not
    /// be able to point the app at another socket, show invented grants or send the browser elsewhere.
    public static func defaultConfigPath(homeDirectory: String = NSHomeDirectory()) -> String {
        URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("databeets", isDirectory: true)
            .appendingPathComponent("bouncer.toml", isDirectory: false)
            .path
    }

    /// Resolves the bouncer Unix socket path, ignoring the environment (G6):
    /// 1. `[server] socket_path` in the default `bouncer.toml` (or `configPath`, for tests)
    /// 2. `~/.local/state/databeets/bouncer.sock`
    /// Tests that need another socket pass it explicitly to `UnixSocketHTTPClient(socketPath:)`.
    public static func defaultSocketPath(
        homeDirectory: String = NSHomeDirectory(),
        configPath: String? = nil
    ) -> String {
        let resolvedConfigPath = configPath.map { expandTilde($0, homeDirectory: homeDirectory) }
            ?? defaultConfigPath(homeDirectory: homeDirectory)
        if let tomlSocket = readSocketPathFromTOMLFile(atPath: resolvedConfigPath) {
            return expandTilde(tomlSocket, homeDirectory: homeDirectory)
        }
        return URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("state", isDirectory: true)
            .appendingPathComponent("databeets", isDirectory: true)
            .appendingPathComponent("bouncer.sock", isDirectory: false)
            .path
    }

    private static func readSocketPathFromTOMLFile(atPath path: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? NSNumber,
              size.intValue > 0,
              size.intValue <= maxConfigBytes,
              let data = FileManager.default.contents(atPath: path),
              let content = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return parseSocketPathFromTOML(content)
    }

    /// Parses `[server] socket_path = "..."` (or `'...'`) from `bouncer.toml` without external dependencies.
    public static func parseSocketPathFromTOML(_ content: String) -> String? {
        var currentSection: String?

        for rawLine in content.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }

            if trimmed.hasPrefix("[") {
                // Table header like `[server]` or `[providers.github]` or `[[array]]`
                let stripped = stripTOMLComment(from: trimmed).trimmingCharacters(in: .whitespaces)
                if stripped.hasPrefix("[[") && stripped.hasSuffix("]]") {
                    currentSection = String(stripped.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                } else if stripped.hasPrefix("[") && stripped.hasSuffix("]") {
                    currentSection = String(stripped.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                }
                continue
            }

            guard currentSection == "server" else { continue }
            guard let eqIdx = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
            guard key == "socket_path" else { continue }

            let rhs = trimmed[trimmed.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
            if let value = parseTOMLStringValue(rhs)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty
            {
                return value
            }
        }
        return nil
    }

    private static func stripTOMLComment(from line: String) -> String {
        var inDouble = false
        var inSingle = false
        var escaped = false
        var out = String()
        for ch in line {
            if escaped {
                out.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inDouble {
                out.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "#" && !inDouble && !inSingle {
                break
            }
            out.append(ch)
        }
        return out
    }

    private static func parseTOMLStringValue(_ raw: String) -> String? {
        if raw.hasPrefix("\"") {
            var result = String()
            var escaped = false
            var index = raw.index(after: raw.startIndex)
            while index < raw.endIndex {
                let ch = raw[index]
                if escaped {
                    switch ch {
                    case "\\": result.append("\\")
                    case "\"": result.append("\"")
                    case "t": result.append("\t")
                    case "n": result.append("\n")
                    case "r": result.append("\r")
                    default: result.append(ch)
                    }
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    let trailing = raw[raw.index(after: index)...].trimmingCharacters(in: .whitespaces)
                    if trailing.isEmpty || trailing.hasPrefix("#") {
                        return result
                    }
                    return nil
                } else {
                    result.append(ch)
                }
                index = raw.index(after: index)
            }
            return nil
        }

        if raw.hasPrefix("'") {
            let afterOpen = raw.index(after: raw.startIndex)
            guard let closeIdx = raw[afterOpen...].firstIndex(of: "'") else {
                return nil
            }
            let trailing = raw[raw.index(after: closeIdx)...].trimmingCharacters(in: .whitespaces)
            guard trailing.isEmpty || trailing.hasPrefix("#") else {
                return nil
            }
            return String(raw[afterOpen..<closeIdx])
        }

        return nil
    }

    public static func expandTilde(
        _ path: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        if path == "~" {
            return homeDirectory
        }
        if path.hasPrefix("~/") {
            return homeDirectory + String(path.dropFirst())
        }
        return path
    }

    public func send(
        method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil
    ) async throws -> UnixHTTPResponse {
        let sockPath = socketPath
        let timeout = timeoutSeconds
        let identity = identity
        return try await withCheckedThrowingContinuation { continuation in
            Self.ioQueue.async {
                do {
                    let response = try Self.performRequestSync(
                        socketPath: sockPath,
                        timeoutSeconds: timeout,
                        identity: identity,
                        method: method,
                        path: path,
                        headers: headers,
                        body: body
                    )
                    continuation.resume(returning: response)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Verifies that the Unix socket and its parent directory are not symlinks, are owned by the
    /// effective user, and have no group/other permissions (`mode & 0o077 == 0`) (T11).
    /// Only the socket and its parent folder are checked, so other files in that folder (such as the
    /// server's `bouncer.sock.lock`) do not matter.
    static func verifySocketTrust(socketPath: String, expectedUID: uid_t = Darwin.geteuid()) throws {
        guard !socketPath.isEmpty, !socketPath.hasSuffix("/"), !socketPath.contains("\0") else {
            throw UnixSocketHTTPError.invalidSocketPath(socketPath)
        }

        var sockStat = stat()
        if Darwin.lstat(socketPath, &sockStat) != 0 {
            let code = errno
            if code == ENOENT || code == ENOTDIR {
                throw UnixSocketHTTPError.socketNotFound(socketPath)
            }
            throw UnixSocketHTTPError.ioError(
                operation: "lstat",
                errnoCode: code,
                message: String(cString: strerror(code))
            )
        }

        let sockType = sockStat.st_mode & S_IFMT
        if sockType == S_IFLNK {
            throw UnixSocketHTTPError.untrustedSocket("Socket path is a symlink: \(socketPath)")
        }
        if sockType != S_IFSOCK {
            throw UnixSocketHTTPError.untrustedSocket("Path is not a Unix domain socket: \(socketPath)")
        }
        if sockStat.st_uid != expectedUID {
            throw UnixSocketHTTPError.untrustedSocket(
                "Socket owner UID \(sockStat.st_uid) does not match current user \(expectedUID)"
            )
        }
        if (sockStat.st_mode & 0o077) != 0 {
            let modeOctal = String(sockStat.st_mode & 0o777, radix: 8)
            throw UnixSocketHTTPError.untrustedSocket(
                "Socket has unsafe permissions (0\(modeOctal)): \(socketPath)"
            )
        }

        let parentDir = (socketPath as NSString).deletingLastPathComponent
        guard !parentDir.isEmpty else {
            throw UnixSocketHTTPError.invalidSocketPath(socketPath)
        }

        var dirStat = stat()
        if Darwin.lstat(parentDir, &dirStat) != 0 {
            let code = errno
            throw UnixSocketHTTPError.ioError(
                operation: "lstat",
                errnoCode: code,
                message: String(cString: strerror(code))
            )
        }

        let dirType = dirStat.st_mode & S_IFMT
        if dirType == S_IFLNK {
            throw UnixSocketHTTPError.untrustedSocket("Socket directory is a symlink: \(parentDir)")
        }
        if dirType != S_IFDIR {
            throw UnixSocketHTTPError.untrustedSocket("Socket parent is not a directory: \(parentDir)")
        }
        if dirStat.st_uid != expectedUID {
            throw UnixSocketHTTPError.untrustedSocket(
                "Socket directory owner UID \(dirStat.st_uid) does not match current user \(expectedUID)"
            )
        }
        if (dirStat.st_mode & 0o077) != 0 {
            let modeOctal = String(dirStat.st_mode & 0o777, radix: 8)
            throw UnixSocketHTTPError.untrustedSocket(
                "Socket directory has unsafe permissions (0\(modeOctal)): \(parentDir)"
            )
        }
    }

    private static func remainingSeconds(until deadline: ContinuousClock.Instant) throws -> TimeInterval {
        let remaining = ContinuousClock.now.duration(to: deadline)
        let (seconds, attoseconds) = remaining.components
        let total = Double(seconds) + Double(attoseconds) / 1e18
        if total <= 0 {
            throw UnixSocketHTTPError.timeout
        }
        return total
    }

    private static func applySocketTimeouts(fd: Int32, remaining: TimeInterval) {
        var tv = makeTimeval(seconds: remaining)
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &tv,
            socklen_t(MemoryLayout<timeval>.size)
        )
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &tv,
            socklen_t(MemoryLayout<timeval>.size)
        )
    }

    private static func performRequestSync(
        socketPath: String,
        timeoutSeconds: TimeInterval,
        identity: SocketIdentity,
        method: String,
        path: String,
        headers: [String: String],
        body: Data?
    ) throws -> UnixHTTPResponse {
        let pathUTF8 = Array(socketPath.utf8)
        var addr = sockaddr_un()
        let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard !pathUTF8.isEmpty, pathUTF8.count < maxSunPath else {
            throw UnixSocketHTTPError.invalidSocketPath(socketPath)
        }

        // Pre-connect lstat checks on socket and parent directory (T11).
        let expectedUID = identity.currentUID()
        try verifySocketTrust(socketPath: socketPath, expectedUID: expectedUID)

        let deadline = ContinuousClock.now.advanced(
            by: .milliseconds(Int64((timeoutSeconds * 1000).rounded()))
        )

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let code = errno
            throw UnixSocketHTTPError.ioError(
                operation: "socket",
                errnoCode: code,
                message: String(cString: strerror(code))
            )
        }
        defer { _ = Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        applySocketTimeouts(fd: fd, remaining: try remainingSeconds(until: deadline))

        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in pathUTF8.enumerated() {
                rawBuf[index] = byte
            }
        }

        let connectResult: Int32 = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectResult != 0 {
            let code = errno
            switch code {
            case ENOENT, ENOTDIR:
                throw UnixSocketHTTPError.socketNotFound(socketPath)
            case ECONNREFUSED:
                throw UnixSocketHTTPError.connectionRefused(socketPath)
            case ETIMEDOUT, EAGAIN, EWOULDBLOCK:
                throw UnixSocketHTTPError.timeout
            default:
                throw UnixSocketHTTPError.ioError(
                    operation: "connect",
                    errnoCode: code,
                    message: String(cString: strerror(code))
                )
            }
        }

        // Post-connect peer UID verification (T11).
        guard let peerUID = identity.peerUID(fd) else {
            let code = errno
            throw UnixSocketHTTPError.untrustedSocket(
                "Could not verify socket peer identity (errno \(code): \(String(cString: strerror(code))))"
            )
        }
        if peerUID != expectedUID {
            throw UnixSocketHTTPError.untrustedSocket(
                "Socket peer UID \(peerUID) does not match current user \(expectedUID)"
            )
        }

        let requestData = buildHTTPRequest(
            method: method,
            path: path,
            headers: headers,
            body: body
        )
        try writeAll(fd: fd, data: requestData, deadline: deadline)

        let rawResponse = try readAll(fd: fd, deadline: deadline)
        return try parseHTTPResponse(rawResponse)
    }

    private static func makeTimeval(seconds: TimeInterval) -> timeval {
        let clamped = max(0.001, seconds)
        let whole = Int(clamped)
        let fracMicros = Int32(((clamped - Double(whole)) * 1_000_000).rounded())
        if whole == 0 && fracMicros <= 0 {
            return timeval(tv_sec: 0, tv_usec: 1_000)
        }
        if fracMicros >= 1_000_000 {
            return timeval(tv_sec: whole + 1, tv_usec: 0)
        }
        return timeval(tv_sec: whole, tv_usec: fracMicros)
    }

    private static func buildHTTPRequest(
        method: String,
        path: String,
        headers: [String: String],
        body: Data?
    ) -> Data {
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        var headerLines: [String] = [
            "\(method) \(normalizedPath) HTTP/1.1",
            "Host: localhost",
            "User-Agent: BouncerMac/0.1.1",
            "Accept: application/json",
            "Connection: close",
        ]

        var hasContentType = false
        var hasContentLength = false
        for (key, value) in headers {
            let lower = key.lowercased()
            if lower == "host" || lower == "connection" {
                continue
            }
            if lower == "content-type" {
                hasContentType = true
            } else if lower == "content-length" {
                hasContentLength = true
            }
            headerLines.append("\(key): \(value)")
        }

        let bodyData = body ?? Data()
        let methodUpper = method.uppercased()
        if !bodyData.isEmpty || methodUpper == "POST" || methodUpper == "PATCH" || methodUpper == "PUT" {
            if !hasContentType && !bodyData.isEmpty {
                headerLines.append("Content-Type: application/json")
            }
            if !hasContentLength {
                headerLines.append("Content-Length: \(bodyData.count)")
            }
        }

        var result = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if !bodyData.isEmpty {
            result.append(bodyData)
        }
        return result
    }

    private static func writeAll(fd: Int32, data: Data, deadline: ContinuousClock.Instant) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let remainingTime = try remainingSeconds(until: deadline)
                var tv = makeTimeval(seconds: remainingTime)
                _ = Darwin.setsockopt(
                    fd,
                    SOL_SOCKET,
                    SO_SNDTIMEO,
                    &tv,
                    socklen_t(MemoryLayout<timeval>.size)
                )

                let remaining = rawBuffer.count - offset
                let sent = Darwin.send(fd, base.advanced(by: offset), remaining, 0)
                if sent > 0 {
                    offset += sent
                    continue
                }
                if sent < 0 {
                    let code = errno
                    if code == EINTR {
                        continue
                    }
                    if code == EAGAIN || code == EWOULDBLOCK || code == ETIMEDOUT {
                        throw UnixSocketHTTPError.timeout
                    }
                    throw UnixSocketHTTPError.ioError(
                        operation: "send",
                        errnoCode: code,
                        message: String(cString: strerror(code))
                    )
                }
                throw UnixSocketHTTPError.ioError(
                    operation: "send",
                    errnoCode: EPIPE,
                    message: "Socket closed while sending request"
                )
            }
        }
    }

    /// Reads one HTTP response. The loop enforces the size caps itself and stops as soon as the response
    /// is complete (headers plus `Content-Length` bytes, or the last chunk), so a peer that keeps the
    /// connection open cannot turn a complete response into a timeout, and an over-long body without
    /// `Content-Length` is refused as soon as it passes the cap rather than when the peer closes (U15).
    private static func readAll(fd: Int32, deadline: ContinuousClock.Instant) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        let maxWireBytes = maxResponseBytes + maxHeaderBytes
        var head: ParsedHead?

        while true {
            if let head, try responseIsComplete(result, head: head) {
                break
            }

            let remainingTime = try remainingSeconds(until: deadline)
            var tv = makeTimeval(seconds: remainingTime)
            _ = Darwin.setsockopt(
                fd,
                SOL_SOCKET,
                SO_RCVTIMEO,
                &tv,
                socklen_t(MemoryLayout<timeval>.size)
            )

            let received = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                Darwin.recv(fd, rawBuf.baseAddress, rawBuf.count, 0)
            }
            if received > 0 {
                result.append(contentsOf: buffer[0..<received])
                if result.count > maxWireBytes {
                    throw UnixSocketHTTPError.malformedResponse("Response exceeds 2 MiB limit")
                }
                if head == nil {
                    head = try parseHead(result)
                    if head == nil && result.count > maxHeaderBytes + 4 {
                        throw UnixSocketHTTPError.malformedResponse("HTTP response headers exceed limit")
                    }
                }
                continue
            }
            if received == 0 {
                break
            }
            let code = errno
            if code == EINTR {
                continue
            }
            if code == EAGAIN || code == EWOULDBLOCK || code == ETIMEDOUT {
                throw UnixSocketHTTPError.timeout
            }
            throw UnixSocketHTTPError.ioError(
                operation: "recv",
                errnoCode: code,
                message: String(cString: strerror(code))
            )
        }
        return result
    }

    /// How the body of a response is delimited.
    enum BodyFraming: Equatable {
        case contentLength(Int)
        case chunked
        case untilClose
    }

    struct ParsedHead {
        let statusCode: Int
        let reasonPhrase: String
        let headers: [String: String]
        /// Offset of the first body byte in the raw response.
        let bodyStart: Int
        let framing: BodyFraming
    }

    /// Parses the status line and headers once the header terminator has arrived; `nil` before that.
    static func parseHead(_ raw: Data) throws -> ParsedHead? {
        let crlfSep = Data("\r\n\r\n".utf8)
        let lfSep = Data("\n\n".utf8)

        let headerRange: Range<Data.Index>
        let lineSeparator: String
        if let found = raw.range(of: crlfSep) {
            headerRange = found
            lineSeparator = "\r\n"
        } else if let found = raw.range(of: lfSep) {
            headerRange = found
            lineSeparator = "\n"
        } else {
            return nil
        }

        let headerData = raw[raw.startIndex..<headerRange.lowerBound]
        if headerData.count > maxHeaderBytes {
            throw UnixSocketHTTPError.malformedResponse("HTTP response headers exceed limit")
        }
        guard let headerString = String(data: headerData, encoding: .utf8)
                ?? String(data: headerData, encoding: .isoLatin1)
        else {
            throw UnixSocketHTTPError.malformedResponse("Unreadable HTTP response headers")
        }

        let lines = headerString.components(separatedBy: lineSeparator)
        guard let statusLine = lines.first, !statusLine.isEmpty else {
            throw UnixSocketHTTPError.malformedResponse("Empty HTTP status line")
        }

        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard statusParts.count >= 2,
              statusParts[0].uppercased().hasPrefix("HTTP/"),
              let statusCode = Int(statusParts[1])
        else {
            throw UnixSocketHTTPError.malformedResponse("Invalid status line: \(statusLine)")
        }
        let reasonPhrase = statusParts.count >= 3 ? String(statusParts[2]) : ""

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[name] {
                headers[name] = "\(existing), \(value)"
            } else {
                headers[name] = value
            }
        }

        let framing: BodyFraming
        if let te = headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
            framing = .chunked
        } else if let lengthStr = headers["content-length"] {
            // Repeated headers are joined with ", "; accept them only if every value is the same.
            let values = Set(lengthStr.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            guard values.count == 1, let only = values.first,
                  !only.isEmpty, only.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let expected = Int(only)
            else {
                throw UnixSocketHTTPError.malformedResponse("Invalid Content-Length: \(lengthStr)")
            }
            if expected > maxResponseBytes {
                throw UnixSocketHTTPError.malformedResponse("Response body exceeds 2 MiB limit")
            }
            framing = .contentLength(expected)
        } else {
            framing = .untilClose
        }

        return ParsedHead(
            statusCode: statusCode,
            reasonPhrase: reasonPhrase,
            headers: headers,
            bodyStart: raw.distance(from: raw.startIndex, to: headerRange.upperBound),
            framing: framing
        )
    }

    /// True once the whole body has arrived; throws as soon as the body passes the size cap.
    private static func responseIsComplete(_ raw: Data, head: ParsedHead) throws -> Bool {
        let bodyCount = raw.count - head.bodyStart
        switch head.framing {
        case .contentLength(let expected):
            return bodyCount >= expected
        case .untilClose:
            if bodyCount > maxResponseBytes {
                throw UnixSocketHTTPError.malformedResponse("Response body exceeds 2 MiB limit")
            }
            return false
        case .chunked:
            // Chunk-size lines add framing on top of the payload; allow for it before refusing.
            if bodyCount > maxResponseBytes + maxHeaderBytes {
                throw UnixSocketHTTPError.malformedResponse("Response body exceeds 2 MiB limit")
            }
            return chunkedBodyIsComplete(raw.suffix(from: raw.startIndex + head.bodyStart))
        }
    }

    /// Walks the chunk framing without copying; true when the last (zero) chunk and the final empty
    /// line have arrived. Malformed framing returns false: the parser reports it once the peer closes.
    static func chunkedBodyIsComplete(_ data: Data) -> Bool {
        let crlf = Data("\r\n".utf8)
        var index = data.startIndex
        while index < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex),
                  let sizeLine = String(data: data[index..<lineEnd.lowerBound], encoding: .ascii),
                  let size = Int(
                      sizeLine.split(separator: ";", maxSplits: 1).first?
                          .trimmingCharacters(in: .whitespaces) ?? "",
                      radix: 16
                  ),
                  size >= 0
            else {
                return false
            }
            index = lineEnd.upperBound
            if size == 0 {
                // No trailers: an empty line follows at once. With trailers: they end with an empty line.
                if data[index...].starts(with: crlf) { return true }
                return data.range(of: Data("\r\n\r\n".utf8), in: index..<data.endIndex) != nil
            }
            guard size <= data.distance(from: index, to: data.endIndex) - 2 else {
                return false
            }
            index = data.index(index, offsetBy: size + 2)
        }
        return false
    }

    static func parseHTTPResponse(_ raw: Data) throws -> UnixHTTPResponse {
        guard let head = try parseHead(raw) else {
            throw UnixSocketHTTPError.malformedResponse("Missing HTTP header terminator")
        }

        let bodySlice = Data(raw[(raw.startIndex + head.bodyStart)..<raw.endIndex])
        let decodedBody: Data
        switch head.framing {
        case .chunked:
            decodedBody = try decodeChunkedBody(bodySlice)
        case .contentLength(let expected):
            if bodySlice.count < expected {
                throw UnixSocketHTTPError.malformedResponse(
                    "Truncated body: expected \(expected) bytes, got \(bodySlice.count)"
                )
            }
            decodedBody = Data(bodySlice.prefix(expected))
        case .untilClose:
            if bodySlice.count > maxResponseBytes {
                throw UnixSocketHTTPError.malformedResponse("Response body exceeds 2 MiB limit")
            }
            decodedBody = bodySlice
        }

        if decodedBody.count > maxResponseBytes {
            throw UnixSocketHTTPError.malformedResponse("Response body exceeds 2 MiB limit")
        }

        return UnixHTTPResponse(
            statusCode: head.statusCode,
            reasonPhrase: head.reasonPhrase,
            headers: head.headers,
            body: decodedBody
        )
    }

    private static func decodeChunkedBody(_ data: Data) throws -> Data {
        var result = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)

        while index < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex) else {
                throw UnixSocketHTTPError.malformedResponse("Missing CRLF after chunk size")
            }
            let sizeLineData = data[index..<lineEnd.lowerBound]
            guard let sizeLine = String(data: sizeLineData, encoding: .ascii) else {
                throw UnixSocketHTTPError.malformedResponse("Invalid chunk size encoding")
            }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                throw UnixSocketHTTPError.malformedResponse("Invalid chunk size: \(sizeLine)")
            }

            index = lineEnd.upperBound
            if chunkSize == 0 {
                break
            }
            // Subtract instead of adding: `result.count + chunkSize` overflows (and traps) for a chunk
            // size near Int.max after a non-empty chunk (U15).
            guard chunkSize <= maxResponseBytes - result.count else {
                throw UnixSocketHTTPError.malformedResponse("Response body exceeds 2 MiB limit")
            }
            guard let chunkEnd = data.index(index, offsetBy: chunkSize, limitedBy: data.endIndex) else {
                throw UnixSocketHTTPError.malformedResponse("Truncated chunk payload")
            }
            result.append(data[index..<chunkEnd])
            index = chunkEnd

            guard let trailingEnd = data.index(index, offsetBy: 2, limitedBy: data.endIndex),
                  data[index..<trailingEnd] == crlf
            else {
                throw UnixSocketHTTPError.malformedResponse("Missing CRLF after chunk payload")
            }
            index = trailingEnd
        }

        return result
    }
}
