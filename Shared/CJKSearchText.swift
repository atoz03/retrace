import Foundation

/// Bigram forms of CJK text for SQLite FTS5 with the stock `unicode61` tokenizer.
///
/// unicode61 splits only at spaces and punctuation, so an unspaced run such as
/// "微信设置" is one token and a search for "微信" never reaches it. The index keeps
/// a shadow column (`cjk`) holding each run as overlapping bigrams
/// ("微信 信设 设置"), and queries become bigram phrases ("性能优化" → "性能 能优 优化"),
/// which match any text containing the run. Both sides use the same functions here,
/// so no custom tokenizer is registered and SQLCipher/plain SQLite read the same file.
///
/// Layout of the shadow text, per word that contains CJK (a word is a maximal run of
/// letters and digits, as unicode61 sees it):
/// - a CJK run of two or more characters adds its bigrams, in order;
/// - a one-character run adds that character;
/// - Latin or digit parts of the same word add themselves lowercased, so
///   "使用Python编写" also matches "python".
/// The last character of every longer run is appended after all words, so a
/// one-character query matches as a prefix (`"信"*`) without breaking the adjacency
/// that multi-character phrases rely on. Text without CJK produces an empty string.
public enum CJKSearchText {
    /// FTS5 column holding the shadow text in the native `searchRanking` table.
    public static let columnName = "cjk"

    /// Scripts written without spaces between words (Han, kana, Bopomofo) and Hangul.
    /// Only letters count; CJK punctuation separates words like any other punctuation.
    public static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x11FF,   // Hangul Jamo
             0x2E80...0x2FDF,   // CJK radicals, Kangxi radicals
             0x3005...0x3007,   // 々 〆 〇
             0x3021...0x3029,   // Hangzhou numerals
             0x3031...0x3035,   // kana repeat marks
             0x3038...0x303C,
             0x3040...0x30FF,   // Hiragana, Katakana
             0x3100...0x312F,   // Bopomofo
             0x3130...0x318F,   // Hangul compatibility Jamo
             0x31A0...0x31BF,   // Bopomofo extended
             0x31F0...0x31FF,   // Katakana phonetic extensions
             0x3400...0x4DBF,   // CJK extension A
             0x4E00...0x9FFF,   // CJK unified ideographs
             0xA960...0xA97F,   // Hangul Jamo extended A
             0xAC00...0xD7AF,   // Hangul syllables
             0xD7B0...0xD7FF,   // Hangul Jamo extended B
             0xF900...0xFAFF,   // CJK compatibility ideographs
             0xFF66...0xFF9F,   // halfwidth Katakana
             0xFFA0...0xFFDC,   // halfwidth Hangul
             0x1B000...0x1B16F, // kana supplement and extensions
             0x20000...0x323AF: // CJK extensions B–H, compatibility supplement
            return scalar.properties.isAlphabetic || scalar.properties.numericType != nil
        default:
            return false
        }
    }

    public static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isCJK)
    }

    /// UTF-8 fast path for the SQLite backfill: no CJK code point starts below 0xE1.
    public static func mayContainCJK(utf8 bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        bytes.contains { $0 >= 0xE1 }
    }

    /// Shadow text for the `cjk` column built from the given column values.
    public static func indexText(for texts: [String?]) -> String {
        var sequence: [String] = []
        var tails: [String] = []
        for text in texts {
            guard let text, containsCJK(text) else { continue }
            for word in words(in: text) where word.contains(where: isCJK) {
                appendTokens(of: word, to: &sequence, tails: &tails)
            }
        }
        guard !sequence.isEmpty else { return "" }
        return (sequence + tails).joined(separator: " ")
    }

    public static func indexText(for text: String) -> String {
        indexText(for: [text])
    }

    /// Search form of one query term or quoted phrase that contains CJK.
    public struct QueryParts: Sendable, Equatable {
        /// Quoted FTS5 phrase for the `cjk` column, with `*` when the last token
        /// must match as a prefix. Never empty.
        public let phrase: String
        /// Words of a quoted phrase that contain no CJK; they are not in the shadow
        /// column and must be matched in the ordinary text columns.
        public let latinWords: [String]
    }

    /// nil when `text` has no CJK and should use the ordinary columns unchanged.
    /// `prefixLatinTail` keeps the usual prefix matching of an unquoted term whose
    /// last part is Latin ("微信We" matches "微信wechat").
    public static func queryParts(for text: String, prefixLatinTail: Bool) -> QueryParts? {
        guard containsCJK(text) else { return nil }
        var tokens: [String] = []
        var latinWords: [String] = []
        var prefix = false
        for word in words(in: text) {
            guard word.contains(where: isCJK) else {
                latinWords.append(String(String.UnicodeScalarView(word)))
                continue
            }
            var tails: [String] = []
            appendTokens(of: word, to: &tokens, tails: &tails)
            let segments = segments(of: word)
            if let last = segments.last {
                prefix = last.isCJK ? last.scalars.count == 1 : prefixLatinTail
            }
        }
        guard !tokens.isEmpty else { return nil }
        let phrase = "\"" + tokens.joined(separator: " ") + "\"" + (prefix ? "*" : "")
        return QueryParts(phrase: phrase, latinWords: latinWords)
    }

    // MARK: - Tokenization shared by index and query

    private struct Segment {
        var scalars: [Unicode.Scalar]
        let isCJK: Bool
    }

    /// Letters, digits and combining marks form words, as in unicode61; anything else
    /// (spaces, punctuation, symbols) separates them.
    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        if isCJK(scalar) { return true }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber,
             .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return false
        }
    }

    private static func words(in text: String) -> [[Unicode.Scalar]] {
        var result: [[Unicode.Scalar]] = []
        var current: [Unicode.Scalar] = []
        for scalar in text.unicodeScalars {
            if isWordScalar(scalar) {
                current.append(scalar)
            } else if !current.isEmpty {
                result.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func segments(of word: [Unicode.Scalar]) -> [Segment] {
        var result: [Segment] = []
        for scalar in word {
            let cjk = isCJK(scalar)
            if let last = result.indices.last, result[last].isCJK == cjk {
                result[last].scalars.append(scalar)
            } else {
                result.append(Segment(scalars: [scalar], isCJK: cjk))
            }
        }
        return result
    }

    private static func appendTokens(of word: [Unicode.Scalar], to sequence: inout [String], tails: inout [String]) {
        for segment in segments(of: word) {
            guard segment.isCJK else {
                sequence.append(String(String.UnicodeScalarView(segment.scalars)).lowercased())
                continue
            }
            let run = segment.scalars
            guard run.count > 1 else {
                sequence.append(String(run[0]))
                continue
            }
            for index in 0..<(run.count - 1) {
                var bigram = String.UnicodeScalarView()
                bigram.append(run[index])
                bigram.append(run[index + 1])
                sequence.append(String(bigram))
            }
            tails.append(String(run[run.count - 1]))
        }
    }
}
