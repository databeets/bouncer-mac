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
        // No percent-encoding anywhere: the path must be literally `/login` or `/` and login codes
        // use only [A-Za-z0-9._~-], so `%6cogin` or `code=%41` are refused rather than decoded.
        if scalar == "%" {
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

/// Sanitizes and length-caps server-supplied text before rendering in SwiftUI (T11, U15).
///
/// Strips ASCII control characters (`U+0000..U+001F`, `U+007F`), C1 controls (`U+0080..U+009F`), every
/// format character (Unicode category Cf: BiDi marks, overrides and isolates, zero-width characters,
/// U+00AD, U+2060..U+2064, U+FEFF, U+FFF9..U+FFFB, the tag block U+E0000..U+E007F, ...), line and paragraph
/// separators (Zl U+2028, Zp U+2029) and invisible fillers that are not Cf (U+034F, U+115F, U+1160,
/// U+180E, U+3164, U+FFA0). Then caps to `maxLength` characters and also by Unicode scalars: at most
/// four scalars per character (a letter with 5,000 combining marks keeps three of them) and
/// `4 * maxLength` in all.
/// With `preserveLineBreaks`, `\n` (and `\r\n`, folded to `\n`) is kept; all other controls go.
public func sanitizeDisplayText(_ text: String, maxLength: Int = 120, preserveLineBreaks: Bool = false) -> String {
    guard maxLength > 0 else { return "" }

    var cleaned = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
        if preserveLineBreaks && scalar.value == 0x0A {
            cleaned.append(scalar)
            continue
        }
        if isHiddenDisplayScalar(scalar) {
            continue
        }
        cleaned.append(scalar)
    }

    let maxScalarsPerCharacter = 4
    let maxScalars = maxLength * maxScalarsPerCharacter
    var kept: [[Unicode.Scalar]] = []
    var scalarCount = 0
    var truncated = false
    for character in String(cleaned) {
        if kept.count == maxLength {
            truncated = true
            break
        }
        let scalars = Array(character.unicodeScalars.prefix(maxScalarsPerCharacter))
        if scalarCount + scalars.count > maxScalars {
            truncated = true
            break
        }
        kept.append(scalars)
        scalarCount += scalars.count
    }

    // As before: room for one character keeps that character; otherwise the last slot is "…".
    let addEllipsis = truncated && maxLength > 1
    if addEllipsis {
        kept = Array(kept.prefix(maxLength - 1))
    }
    var out = String.UnicodeScalarView()
    for scalars in kept {
        out.append(contentsOf: scalars)
    }
    if addEllipsis {
        out.append("…")
    }
    return String(out)
}

/// Characters that render as nothing (or reorder or split lines) and so can hide or disguise text.
func isHiddenDisplayScalar(_ scalar: Unicode.Scalar) -> Bool {
    let v = scalar.value
    if v <= 0x1F || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
        return true  // C0 and C1 controls
    }
    switch scalar.properties.generalCategory {
    case .format, .lineSeparator, .paragraphSeparator:
        return true  // Cf, Zl, Zp
    default:
        break
    }
    switch v {
    case 0x00AD,  // soft hyphen (Cf, listed for clarity)
         0x034F,  // combining grapheme joiner
         0x061C,  // Arabic letter mark
         0x115F, 0x1160,  // Hangul choseong/jungseong fillers
         0x180E,  // Mongolian vowel separator
         0x200B...0x200F,  // zero-width characters, LRM, RLM
         0x202A...0x202E,  // BiDi embeddings and overrides
         0x2060...0x2064,  // word joiner, invisible operators
         0x2066...0x2069,  // BiDi isolates
         0x3164,  // Hangul filler
         0xFEFF,  // zero-width no-break space
         0xFFA0,  // halfwidth Hangul filler
         0xFFF9...0xFFFB,  // interlinear annotation
         0xE0000...0xE007F:  // tag block
        return true
    default:
        return false
    }
}
