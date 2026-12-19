import Foundation

/// Text rules that match JavaScript's. Grocery text is shared with web, and Swift's
/// own rules differ: `==` and `contains` treat `é` written two ways as equal, `\r\n`
/// is one `Character`, and regex `\s` and `\d` cover other characters.
nonisolated enum WebText {

    /// What JavaScript's `\s` and `trim()` match.
    static let whitespace = Set<Unicode.Scalar>(
        ("\t\n\u{0B}\u{0C}\r \u{A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}"
            + "\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}").unicodeScalars
    )

    /// The same set as a regex character class.
    static let whitespaceClass = "[\\t\\n\\x0B\\f\\r \\u00A0\\u1680\\u2000-\\u200A\\u2028\\u2029\\u202F\\u205F\\u3000\\uFEFF]"

    static func trim(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: { !whitespace.contains($0) }),
              let last = scalars.lastIndex(where: { !whitespace.contains($0) }) else { return "" }
        return String(scalars[first...last])
    }

    /// Lowercase without the device's language. `String.lowercased()` gets a final
    /// Greek sigma wrong; `NSString`'s agrees with web.
    static func lowercase(_ text: String) -> String { (text as NSString).lowercased }

    /// For comparing and looking up ids, names and addresses by their exact bytes.
    static func key(_ text: String) -> [UInt8] { Array(text.utf8) }

    static func same(_ a: String?, _ b: String?) -> Bool { a.map(key) == b.map(key) }

    static func hasPrefix(_ text: String, _ prefix: String) -> Bool { text.utf8.starts(with: prefix.utf8) }

    static func hasSuffix(_ text: String, _ suffix: String) -> Bool {
        text.utf8.reversed().starts(with: suffix.utf8.reversed())
    }

    static func contains(_ text: String, _ other: String) -> Bool {
        let text = Array(text.utf8), other = Array(other.utf8)
        guard !other.isEmpty else { return true }
        guard text.count >= other.count else { return false }
        return (0...(text.count - other.count)).contains { text[$0..<($0 + other.count)].elementsEqual(other) }
    }

    static func lines(_ text: String) -> [String] {
        text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
    }

    /// Drops repeats, keeping the first of each, comparing exact bytes.
    static func distinct(_ values: [String]) -> [String] {
        var seen = Set<[UInt8]>()
        return values.filter { seen.insert(key($0)).inserted }
    }
}
