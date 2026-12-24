import Foundation

/// ✨ Enhance v1 — honest, local, rule-based cleanup (NOT an AI model).
/// Structured behind `TextEnhancer` so v2 can swap in a small local LLM
/// (e.g. Qwen2.5-1.5B/3B GGUF via llama.cpp) without touching the keyboard.
protocol TextEnhancer {
    func enhance(_ text: String) -> String
}

struct RuleBasedEnhancer: TextEnhancer {
    var removeFillers: Bool = true

    /// Filler words/phrases removed only when repeated or standalone-ish.
    /// Kept conservative: a single يعني is often meaningful in Shami speech.
    private let fillers = ["يعني", "هيك", "طيب يعني", "إنه يعني", "انو يعني"]

    func enhance(_ input: String) -> String {
        var text = input
        // Normalize whitespace and Arabic punctuation spacing.
        text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: " +([،.؟!؛:])", with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: "([،؛:])([^\\s])", with: "$1 $2", options: .regularExpression)
        // Collapse immediately repeated words: "يعني يعني" -> "يعني", "أنا أنا" -> "أنا".
        text = collapseRepeatedWords(text)
        if removeFillers {
            for filler in fillers {
                // Remove filler at sentence starts: "يعني اليوم رحت" -> "اليوم رحت"
                text = text.replacingOccurrences(
                    of: "(^|[.؟!]\\s*)" + NSRegularExpression.escapedPattern(for: filler) + "\\s+",
                    with: "$1", options: .regularExpression)
                // Remove filler between commas: "رحت، يعني، عالدوام" -> "رحت عالدوام"
                text = text.replacingOccurrences(
                    of: "،\\s*" + NSRegularExpression.escapedPattern(for: filler) + "\\s*،\\s*",
                    with: " ", options: .regularExpression)
            }
        }
        // Common tinyasr confusions seen in testing (context-free, safe ones only).
        let fixes: [(String, String)] = [
            ("كلوب", "كلود"),          // Claude misheard
            ("البرومت", "البرومبت"),    // prompt
            ("بالبرونت", "بالبرومبت"),
            ("ظابط", "ضابط"),
        ]
        for (wrong, right) in fixes {
            text = text.replacingOccurrences(
                of: "(?<![\\p{Arabic}])" + NSRegularExpression.escapedPattern(for: wrong) + "(?![\\p{Arabic}])",
                with: right, options: .regularExpression)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Ensure a final full stop for longer messages without ending punctuation.
        if text.count > 25, let last = text.last, !".؟!…".contains(last) {
            text += "."
        }
        return text
    }

    private func collapseRepeatedWords(_ text: String) -> String {
        var words = text.split(separator: " ").map(String.init)
        var out: [String] = []
        for word in words {
            let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: "،.؟!؛:"))
            if let prev = out.last,
               prev.trimmingCharacters(in: CharacterSet(charactersIn: "،.؟!؛:")) == bare,
               !bare.isEmpty {
                continue
            }
            out.append(word)
        }
        words = out
        return words.joined(separator: " ")
    }
}
