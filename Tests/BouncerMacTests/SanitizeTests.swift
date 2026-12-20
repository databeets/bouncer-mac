import Foundation
import Testing

@testable import BouncerMac

@Suite("Text cleaning (U15)")
struct SanitizeTests {
    @Test("U15: invisible and line-splitting characters the review found are removed")
    func removesReviewLeftovers() {
        let probes: [(String, String)] = [
            ("LS U+2028", "a\u{2028}b"),
            ("PS U+2029", "a\u{2029}b"),
            ("word joiner U+2060", "a\u{2060}b"),
            ("invisible times U+2062", "a\u{2062}b"),
            ("invisible plus U+2064", "a\u{2064}b"),
            ("soft hyphen U+00AD", "a\u{00AD}b"),
            ("CGJ U+034F", "a\u{034F}b"),
            ("Mongolian VS U+180E", "a\u{180E}b"),
            ("tag chars", "a\u{E0001}\u{E0041}\u{E0042}\u{E007F}b"),
            ("interlinear U+FFF9", "a\u{FFF9}\u{FFFA}\u{FFFB}b"),
            ("Hangul filler U+3164", "a\u{3164}b"),
            ("Hangul fillers U+115F U+1160 U+FFA0", "a\u{115F}\u{1160}\u{FFA0}b"),
            ("ALM U+061C", "a\u{061C}b"),
            ("Arabic number sign U+0600 (Cf)", "a\u{0600}b"),
            ("shorthand format U+1BCA0 (Cf)", "a\u{1BCA0}b"),
        ]
        for (label, text) in probes {
            #expect(sanitizeDisplayText(text) == "ab", "\(label) was kept")
        }
    }

    @Test("U15: a character with thousands of combining marks is capped by scalars")
    func capsCombiningMarks() {
        let zalgo = "a" + String(repeating: "\u{0301}", count: 5000)
        let out = sanitizeDisplayText(zalgo, maxLength: 18)
        #expect(out.unicodeScalars.count <= 4)
        #expect(out.unicodeScalars.first == "a")

        let many = String(repeating: "e" + String(repeating: "\u{0301}", count: 50), count: 100)
        let capped = sanitizeDisplayText(many, maxLength: 18)
        #expect(capped.count == 18)
        #expect(capped.hasSuffix("…"))
        #expect(capped.unicodeScalars.count <= 18 * 4)
    }

    @Test("U15: ordinary text survives: accents, CJK, emoji flags, line breaks on request")
    func keepsOrdinaryText() {
        #expect(sanitizeDisplayText("Cafe\u{0301} 東京 🇺🇸 ok") == "Cafe\u{0301} 東京 🇺🇸 ok")
        #expect(sanitizeDisplayText("one\ntwo") == "onetwo")
        #expect(sanitizeDisplayText("one\r\ntwo\u{2028}three", preserveLineBreaks: true) == "one\ntwothree")
        #expect(sanitizeDisplayText(String(repeating: "A", count: 200), maxLength: 32).count == 32)
        #expect(sanitizeDisplayText("abc", maxLength: 1) == "a")
        #expect(sanitizeDisplayText("a", maxLength: 1) == "a")
        #expect(sanitizeDisplayText("abc", maxLength: 0) == "")
    }
}
