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

    /// First sentence alone (fast start), then sentences packed up to `limit` characters.
    static func pieces(_ text: String, limit: Int = 350) -> [String] {
        var sentences: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sub, _, _, _ in
            if let t = sub?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { sentences.append(t) }
        }
        guard sentences.count > 1 else { return text.isEmpty ? [] : [text] }
        var out = [sentences[0]]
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
}
