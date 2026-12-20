import Foundation

/// Validates a UI login URL returned by bouncer over the local Unix socket (T11).
///
/// Only accepts:
/// - Scheme: `http` or `https`
/// - Host: exact loopback (`127.0.0.1`, `localhost`, or `[::1]`) with NO userinfo
/// - Port: explicit numeric port (`1...65535`)
/// - Path + params:
///   - `/login` with a single non-empty `code` query item and no fragment, OR
///   - `/` with fragment `#code=<non-empty>` and no query string or extra fragment parameters.
public func validateLoginURL(_ raw: String) -> URL? {
    guard !raw.isEmpty else { return nil }

    // Reject whitespace, ASCII control chars, DEL, backslashes, and BiDi/invisible chars.
    for scalar in raw.unicodeScalars {
        let v = scalar.value
        if v <= 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
            return nil
        }
        if scalar == "\\" {
            return nil
        }
    }

    // Reject userinfo markers (`@`) in the authority section before parsing.
    guard let schemeSep = raw.range(of: "://") else { return nil }
    let schemeRaw = String(raw[..<schemeSep.lowerBound]).lowercased()
    guard schemeRaw == "http" || schemeRaw == "https" else { return nil }

    let afterScheme = raw[schemeSep.upperBound...]
    let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
    let authority = afterScheme[..<authorityEnd]
    guard !authority.isEmpty, !authority.contains("@"), !authority.contains("%") else {
        return nil
    }

    // Parse authority explicitly so host and explicit port cannot be confused.
    let expectedHost: String
    let portSubstring: Substring
    if authority.hasPrefix("[") {
        guard let closeBracket = authority.firstIndex(of: "]") else { return nil }
        let bracketedHost = authority[authority.index(after: authority.startIndex)..<closeBracket].lowercased()
        guard bracketedHost == "::1" else { return nil }
        let remainder = authority[authority.index(after: closeBracket)...]
        guard remainder.hasPrefix(":") else { return nil }
        expectedHost = "::1"
        portSubstring = remainder.dropFirst()
    } else {
        guard let colonIdx = authority.firstIndex(of: ":") else { return nil }
        let hostPart = String(authority[..<colonIdx]).lowercased()
        guard hostPart == "127.0.0.1" || hostPart == "localhost" else { return nil }
        expectedHost = hostPart
        portSubstring = authority[authority.index(after: colonIdx)...]
    }

    guard !portSubstring.isEmpty,
          portSubstring.allSatisfy({ $0.isASCII && $0.isNumber }),
          let explicitPort = Int(portSubstring),
          (1...65535).contains(explicitPort)
    else {
        return nil
    }

    guard let components = URLComponents(string: raw),
          let scheme = components.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          components.user == nil,
          components.password == nil,
          components.percentEncodedUser == nil,
          components.percentEncodedPassword == nil,
          let parsedHost = components.host?.lowercased(),
          parsedHost == expectedHost || (expectedHost == "::1" && parsedHost == "[::1]"),
          let parsedPort = components.port,
          parsedPort == explicitPort
    else {
        return nil
    }

    switch components.path {
    case "/login":
        guard components.fragment == nil,
              components.percentEncodedFragment == nil,
              let rawQuery = components.percentEncodedQuery,
              !rawQuery.contains("&"),
              let items = components.queryItems,
              items.count == 1,
              items[0].name == "code",
              let code = items[0].value,
              isSafeLoginCode(code)
        else {
            return nil
        }
    case "/":
        guard components.query == nil,
              components.percentEncodedQuery == nil,
              let fragment = components.fragment,
              fragment.hasPrefix("code=")
        else {
            return nil
        }
        let code = String(fragment.dropFirst("code=".count))
        guard isSafeLoginCode(code), !code.contains("&"), !code.contains("#") else {
            return nil
        }
    default:
        return nil
    }

    guard let url = components.url,
          let finalScheme = url.scheme?.lowercased(),
          finalScheme == scheme
    else {
        return nil
    }
    return url
}

private func isSafeLoginCode(_ code: String) -> Bool {
    guard !code.isEmpty, code.count <= 512 else { return false }
    return code.unicodeScalars.allSatisfy { scalar in
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39) // 0-9
            || (v >= 0x41 && v <= 0x5A) // A-Z
            || (v >= 0x61 && v <= 0x7A) // a-z
            || v == 0x2D || v == 0x5F || v == 0x2E || v == 0x7E // - _ . ~
    }
}

/// Sanitizes and length-caps server-supplied text before rendering in SwiftUI (T11).
///
/// Strips ASCII control characters (`U+0000..U+001F`, `U+007F`), C1 controls (`U+0080..U+009F`),
/// BiDi overrides/isolates/marks (`U+061C`, `U+200E..U+200F`, `U+202A..U+202E`, `U+2066..U+2069`),
/// and zero-width characters (`U+200B..U+200D`, `U+FEFF`), then caps to `maxLength`.
public func sanitizeDisplayText(_ text: String, maxLength: Int = 120) -> String {
    guard maxLength > 0 else { return "" }

    var cleaned = String()
    cleaned.reserveCapacity(min(text.count, maxLength))

    for scalar in text.unicodeScalars {
        let v = scalar.value
        let isASCIIControl = v <= 0x1F || v == 0x7F
        let isC1Control = v >= 0x80 && v <= 0x9F
        let isBidiControl = v == 0x061C
            || (v >= 0x200E && v <= 0x200F)
            || (v >= 0x202A && v <= 0x202E)
            || (v >= 0x2066 && v <= 0x2069)
        let isZeroWidth = (v >= 0x200B && v <= 0x200D) || v == 0xFEFF

        if isASCIIControl || isC1Control || isBidiControl || isZeroWidth {
            continue
        }
        cleaned.unicodeScalars.append(scalar)
    }

    guard cleaned.count > maxLength else {
        return cleaned
    }
    if maxLength == 1 {
        return String(cleaned.prefix(1))
    }
    return String(cleaned.prefix(maxLength - 1)) + "…"
}
