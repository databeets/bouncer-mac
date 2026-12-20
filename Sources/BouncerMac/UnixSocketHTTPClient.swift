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
    case connectionRefused(String)
    case timeout
    case ioError(operation: String, errnoCode: Int32, message: String)
    case malformedResponse(String)

    public var isOffline: Bool {
        switch self {
        case .socketNotFound, .connectionRefused:
            return true
        case .invalidSocketPath, .timeout, .ioError, .malformedResponse:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidSocketPath(let path):
            return "Invalid Unix socket path: \(path)"
        case .socketNotFound(let path):
            return "bouncer socket not found at \(path)"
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

public struct UnixSocketHTTPClient: Sendable {
    public let socketPath: String
    public let timeoutSeconds: TimeInterval

    private static let ioQueue = DispatchQueue(
        label: "xyz.databeets.bouncer.unix-http",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static let maxResponseBytes = 16 * 1024 * 1024

    public init(
        socketPath: String = UnixSocketHTTPClient.defaultSocketPath(),
        timeoutSeconds: TimeInterval = 8.0
    ) {
        self.socketPath = Self.expandTilde(socketPath)
        self.timeoutSeconds = max(0.5, timeoutSeconds)
    }

    public static func defaultSocketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        if let override = environment["BOUNCER_SOCKET"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty
        {
            return expandTilde(override, homeDirectory: homeDirectory)
        }
        if let xdgState = environment["XDG_STATE_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !xdgState.isEmpty
        {
            let expanded = expandTilde(xdgState, homeDirectory: homeDirectory)
            return URL(fileURLWithPath: expanded, isDirectory: true)
                .appendingPathComponent("databeets", isDirectory: true)
                .appendingPathComponent("bouncer.sock", isDirectory: false)
                .path
        }
        return URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("state", isDirectory: true)
            .appendingPathComponent("databeets", isDirectory: true)
            .appendingPathComponent("bouncer.sock", isDirectory: false)
            .path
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
        return try await withCheckedThrowingContinuation { continuation in
            Self.ioQueue.async {
                do {
                    let response = try Self.performRequestSync(
                        socketPath: sockPath,
                        timeoutSeconds: timeout,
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

    private static func performRequestSync(
        socketPath: String,
        timeoutSeconds: TimeInterval,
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

        var tv = makeTimeval(seconds: timeoutSeconds)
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

        let requestData = buildHTTPRequest(
            method: method,
            path: path,
            headers: headers,
            body: body
        )
        try writeAll(fd: fd, data: requestData)

        let rawResponse = try readAll(fd: fd)
        return try parseHTTPResponse(rawResponse)
    }

    private static func makeTimeval(seconds: TimeInterval) -> timeval {
        let clamped = max(0.1, seconds)
        let whole = Int(clamped)
        let micros = Int32((clamped - Double(whole)) * 1_000_000)
        return timeval(tv_sec: whole, tv_usec: micros)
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
            "User-Agent: BouncerMac/0.1.0",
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

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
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

    private static func readAll(fd: Int32) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let received = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                Darwin.recv(fd, rawBuf.baseAddress, rawBuf.count, 0)
            }
            if received > 0 {
                result.append(contentsOf: buffer[0..<received])
                if result.count > maxResponseBytes {
                    throw UnixSocketHTTPError.malformedResponse("Response exceeds 16 MiB limit")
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

    static func parseHTTPResponse(_ raw: Data) throws -> UnixHTTPResponse {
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
            throw UnixSocketHTTPError.malformedResponse("Missing HTTP header terminator")
        }

        let headerData = raw[raw.startIndex..<headerRange.lowerBound]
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

        let bodySlice = Data(raw[headerRange.upperBound..<raw.endIndex])
        let decodedBody: Data
        if let te = headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
            decodedBody = try decodeChunkedBody(bodySlice)
        } else if let lengthStr = headers["content-length"], let expected = Int(lengthStr), expected >= 0 {
            if bodySlice.count < expected {
                throw UnixSocketHTTPError.malformedResponse(
                    "Truncated body: expected \(expected) bytes, got \(bodySlice.count)"
                )
            }
            decodedBody = Data(bodySlice.prefix(expected))
        } else {
            decodedBody = bodySlice
        }

        return UnixHTTPResponse(
            statusCode: statusCode,
            reasonPhrase: reasonPhrase,
            headers: headers,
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
