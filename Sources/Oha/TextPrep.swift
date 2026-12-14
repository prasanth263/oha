import Foundation

/// Cleans selected text for speech and splits it into pieces that are
/// synthesized one at a time, so playback starts after the first sentence.
enum TextPrep {
    static func clean(_ raw: String) -> String {
        var s = raw
        let rules: [(String, String)] = [
            ("```[\\s\\S]*?```", " "),                       // fenced code blocks
            ("!?\\[([^\\]]*)\\]\\([^)]*\\)", "$1"),          // markdown links -> label
            ("https?://\\S+|www\\.\\S+", " link "),          // bare URLs
            ("(?m)^\\s{0,3}(#{1,6}|>|[-*+•]|\\d+\\.)\\s+", ""), // heading, quote, list markers
            ("[*_`~]{1,3}", ""),                             // emphasis and inline code marks
            ("[ \\t\\u{00A0}]+", " "),
        ]
        for (pattern, replacement) in rules {
            s = s.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        // A line break without closing punctuation still deserves a pause.
        s = s.replacingOccurrences(of: "([^.!?:;,\\n])\\n+", with: "$1. ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A short opening piece (fast start), then sentences packed up to `limit` characters.
    static func pieces(_ text: String, limit: Int = 350) -> [String] {
        var sentences: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sub, _, _, _ in
            if let t = sub?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { sentences.append(t) }
        }
        guard let first = sentences.first else { return text.isEmpty ? [] : [text] }
        var out = openingPieces(first)
        var current = ""
        for s in sentences.dropFirst() {
            if !current.isEmpty && current.count + s.count + 1 > limit {
                out.append(current)
                current = s
            } else {
                current = current.isEmpty ? s : current + " " + s
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// A long first sentence is cut at its first clause break, so the opening
    /// piece is only a few words and sound starts almost at once.
    private static func openingPieces(_ sentence: String, minHead: Int = 24, maxWhole: Int = 90) -> [String] {
        guard sentence.count > maxWhole else { return [sentence] }
        let chars = Array(sentence)
        for i in minHead..<(chars.count - minHead) where ",;:—".contains(chars[i]) && chars[i + 1] == " " {
            return [String(chars[...i]), String(chars[(i + 2)...])]
        }
        return [sentence]
    }
}
