import Foundation

/// ✨ Enhance v2 — strong local deterministic layer (self-corrections,
/// fillers, punctuation, formatting, common ASR confusions).
/// A downloaded on-device LLM (Qwen GGUF via llama.cpp) will sit behind
/// the same protocol; until its runtime lands, this layer runs alone and
/// always produces a visibly cleaned result for dictated Arabic.
protocol TextEnhancer {
    func enhance(_ text: String) -> String
}

/// English words dictated inside Arabic speech often come back in
/// Arabic letters (Rabee 2026-12-28: English rarely stays English).
/// Deterministic transliteration correction for common terms.
enum EnglishTerms {
    static let map: [String: String] = [
        "واتساب": "WhatsApp", "واتس اب": "WhatsApp", "تيليغرام": "Telegram",
        "تلغرام": "Telegram", "تليغرام": "Telegram", "اونلاين": "online",
        "أونلاين": "online", "ميتينغ": "meeting", "ميتنج": "meeting",
        "ميتينج": "meeting", "كمبيوتر": "computer", "لابتوب": "laptop",
        "موبايل": "mobile", "ايميل": "email", "إيميل": "email",
        "الايميل": "email", "الإيميل": "email", "فايل": "file",
        "الملف": "الملف", "لينك": "link", "ابديت": "update",
        "أبديت": "update", "داونلود": "download", "ابلود": "upload",
        "سكرين": "screen", "كيبورد": "keyboard", "مايك": "mic",
        "انهانس": "Enhance", "إنهانس": "Enhance", "هامس": "HAMS",
        "اوكي": "OK", "أوكي": "OK", "ثانكس": "thanks", "هيلو": "hello",
        "باي": "bye", "سوري": "sorry", "انترنت": "internet",
        "الانترنت": "internet", "الإنترنت": "internet",
        "ابليكيشن": "application", "اكاونت": "account",
        "باسورد": "password", "سيتينغ": "settings", "سيتنغ": "settings",
        "بروفايل": "profile", "فيديو": "video", "اوديو": "audio",
        "تشات": "chat", "جروب": "group", "تيم": "team",
        "اوفيس": "office", "سكول": "school", "كلاس": "class",
        "ليسون": "lesson", "تيتشر": "teacher", "ستودنت": "student",
        "ميسيج": "message", "مسج": "message", "فون": "phone",
        "ويب": "web", "سايت": "site", "لينكدين": "LinkedIn",
        "يوتيوب": "YouTube", "جوجل": "Google", "غوغل": "Google",
        "ايفون": "iPhone", "آيفون": "iPhone", "اندرويد": "Android",
        "وايفاي": "Wi-Fi", "هوم وورك": "homework", "هومورك": "homework",
        "برزنتيشن": "presentation", "بريزنتيشن": "presentation",
        "بروجكت": "project", "تاسك": "task", "ديدلاين": "deadline",
        "شيدول": "schedule", "كالندر": "calendar", "نوتس": "notes",
        "فولدر": "folder", "ديسكتوب": "desktop", "براوزر": "browser",
        "سيرفر": "server", "داتابيس": "database", "كود": "code",
        "باك اب": "backup", "باكاب": "backup", "شير": "share",
        "سيف": "save", "ديليت": "delete", "اديت": "edit",
        "كوبي": "copy", "بيست": "paste", "سند": "send",
        "تشيك": "check", "تيست": "test", "كويز": "quiz",
        "هوم": "home", "وورك": "work", "جوب": "job",
        "ستارت": "start", "ستوب": "stop", "بلاي": "play",
        "بوز": "pause", "ريكورد": "record", "فويس": "voice",
        "نوت": "note", "لايف": "live", "ستريم": "stream",
    ]
    static func correct(_ text: String) -> String {
        var out = text
        // Multi-word keys first, then single tokens with punctuation kept.
        for (ar, en) in map.filter({ $0.key.contains(" ") }) {
            out = out.replacingOccurrences(of: ar, with: en)
        }
        return out.split(separator: " ", omittingEmptySubsequences: false).map { token in
            let t = String(token)
            let core = t.trimmingCharacters(in: CharacterSet(charactersIn: "،.؟!؛:,.?!"))
            guard let en = map[core], en != core else { return t }
            return t.replacingOccurrences(of: core, with: en)
        }.joined(separator: " ")
    }
}

struct RuleBasedEnhancer: TextEnhancer {
    var removeFillers: Bool = true

    func enhance(_ input: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return text }

        text = normalize(text)
        text = applySelfCorrections(text)
        text = collapseRepeatedPhrases(text)
        if removeFillers { text = removeFillerWords(text) }
        text = fixCommonConfusions(text)
        text = EnglishTerms.correct(text)
        text = formatLists(text)
        text = punctuate(text)
        text = normalize(text)
        return text
    }

    // MARK: - Self-corrections («عفواً» / «أقصد»)

    /// "رحت عالدوام عفواً عالجامعة" -> "رحت عالجامعة"
    /// "موعدنا الساعة خمسة أقصد ستة" -> "موعدنا الساعة ستة"
    /// The wrong word/phrase right before the marker is dropped and the
    /// corrected wording after it kept; the marker itself never survives.
    private func applySelfCorrections(_ input: String) -> String {
        var text = input
        let markers = ["يعني قصدي", "قصدي أقول", "قصدي اقول", "أقصد", "اقصد",
                       "عفواً", "عفوا", "قصدي", "تصحيح"]
        // Repeat: a dictation can contain several corrections.
        for _ in 0..<6 {
            var found: (range: Range<String.Index>, marker: String)?
            for marker in markers {
                if let r = text.range(of: "(?<![\\p{Arabic}])" + NSRegularExpression.escapedPattern(for: marker) + "(?![\\p{Arabic}])",
                                      options: .regularExpression) {
                    if found == nil || r.lowerBound < found!.range.lowerBound {
                        found = (r, marker)
                    }
                }
            }
            guard let hit = found else { break }
            let before = String(text[..<hit.range.lowerBound])
                .trimmingCharacters(in: CharacterSet(charactersIn: " ،,"))
            var after = String(text[hit.range.upperBound...])
                .trimmingCharacters(in: CharacterSet(charactersIn: " ،,:"))
            // Strip a leading conjunction glued to the correction.
            if after.hasPrefix("و ") { after = String(after.dropFirst(2)) }
            guard !after.isEmpty else { break }
            // Telegram behaviour (Rabee's example): a trailing correction
            // that merely re-asks with the same question word
            // («شو الأخبار؟ قصدي شو الترتيب؟») is dropped entirely and
            // the original question kept.
            if after.hasPrefix("شو "), before.contains("شو ") {
                text = before
                continue
            }

            var beforeWords = before.split(separator: " ").map(String.init)
            let afterWords = after.split(separator: " ").map(String.init)
            if beforeWords.isEmpty {
                text = after
                continue
            }
            // How much of `before` does the correction replace?
            // Same leading preposition ("عالدوام -> عالجامعة", "بالبيت -> بالمكتب")
            // or a short correction (1-2 words) replaces the last word;
            // a longer correction replaces the last phrase after the
            // final comma/conjunction boundary.
            var dropCount = 1
            // Same-prefix replacement ("عالبيت -> عالمكتب"): drop only
            // from the matching word, keeping the verb before it.
            if let firstAfter = afterWords.first, firstAfter.count >= 3 {
                let prefix = String(firstAfter.prefix(3))
                if let idx = beforeWords.lastIndex(where: { $0.hasPrefix(prefix) }),
                   beforeWords.count - idx <= 3 {
                    dropCount = beforeWords.count - idx
                } else if afterWords.count >= 3 {
                    dropCount = -1 // fall through to clause logic below
                }
            } else if afterWords.count >= 3 {
                dropCount = -1
            }
            if dropCount == -1 {
                // Replace last clause: words after last "،" or " و" boundary,
                // capped so we never eat the whole sentence.
                if let idx = beforeWords.lastIndex(where: { $0.hasSuffix("،") || $0 == "و" }),
                   beforeWords.count - idx - 1 <= 4 {
                    dropCount = beforeWords.count - idx - 1
                } else {
                    dropCount = min(2, beforeWords.count)
                }
            }
            // Never drop a leading subject pronoun alone into emptiness.
            dropCount = min(dropCount, max(0, beforeWords.count - 1))
            if dropCount > 0 { beforeWords.removeLast(dropCount) }
            let joinedBefore = beforeWords.joined(separator: " ")
            text = joinedBefore.isEmpty ? after : joinedBefore + " " + after
        }
        return text
    }

    // MARK: - Fillers & repetition

    private func removeFillerWords(_ input: String) -> String {
        var text = input
        let fillers = ["please", "بليز", "يعني", "هيك", "إيه يعني", "ايه يعني", "اممم", "امم",
                       "آه", "اه", "طيب يعني", "انو", "إنه", "انه"]
        for filler in fillers {
            text = text.replacingOccurrences(
                of: "(?<![\\p{Arabic}])" + NSRegularExpression.escapedPattern(for: filler) + "(?![\\p{Arabic}])\\s*،?\\s*",
                with: "", options: .regularExpression)
        }
        return text
    }

    private func collapseRepeatedPhrases(_ input: String) -> String {
        var words = input.split(separator: " ").map(String.init)
        // Collapse immediate repeats of 1-3 word phrases (stutters/restarts).
        var changed = true
        while changed {
            changed = false
            outer: for size in stride(from: 3, through: 1, by: -1) {
                guard words.count >= size * 2 else { continue }
                for i in 0...(words.count - size * 2) {
                    let a = words[i..<(i + size)].map(bare)
                    let b = words[(i + size)..<(i + size * 2)].map(bare)
                    if a == b, !a.joined().isEmpty {
                        words.removeSubrange(i..<(i + size))
                        changed = true
                        break outer
                    }
                }
            }
        }
        return words.joined(separator: " ")
    }

    private func bare(_ w: String) -> String {
        w.trimmingCharacters(in: CharacterSet(charactersIn: "،.؟!؛:"))
    }

    // MARK: - ASR confusions

    private func fixCommonConfusions(_ input: String) -> String {
        var text = input
        // Acceptance test 2 (2026-12-27): library/reading context —
        // «عالمكتب أجيب كلود جديد… وأقراه» must become مكتبة/كتاب.
        // Context decides: مكتبة+قراءة means book, not Claude/office.
        let bookContext = ["مكتبة", "أقرا", "اقرا", "أقرأ", "قراءة", "كتاب"]
            .contains(where: { text.contains($0) })
            || (text.contains("مكتب") && (text.contains("أجيب") || text.contains("اجيب")))
        if bookContext {
            for wrong in ["كلوب", "كلود"] {
                text = text.replacingOccurrences(
                    of: "(?<![\\p{Arabic}])" + NSRegularExpression.escapedPattern(for: wrong) + "(?![\\p{Arabic}])",
                    with: "كتاب", options: .regularExpression)
            }
            for (wrong, right) in [("عالمكتب", "عالمكتبة"), ("للمكتب", "للمكتبة"),
                                   ("بالمكتب", "بالمكتبة"), ("المكتب", "المكتبة")] {
                text = text.replacingOccurrences(
                    of: "(?<![\\p{Arabic}])" + wrong + "(?![\\p{Arabic}])",
                    with: right, options: .regularExpression)
            }
        }
        let fixes: [(String, String)] = [
            ("كلوب", "كلود"), ("البرومت", "البرومبت"), ("بالبرونت", "بالبرومبت"),
            ("الواتس اب", "واتساب"), ("الواتساب", "واتساب"),
            ("الكي بورد", "الكيبورد"), ("المايكروفون", "الميكروفون"),
            ("انشالله", "إن شاء الله"), ("ان شاء الله", "إن شاء الله"),
            ("ماشالله", "ما شاء الله"), ("الحمدلله", "الحمد لله"),
            ("ظابط", "ضابط"), ("زابط", "ضابط"),
            ("الاخبار", "الأخبار"), // hamza only — keep Levantine شو, no formalising
        ]
        for (wrong, right) in fixes {
            text = text.replacingOccurrences(
                of: "(?<![\\p{Arabic}])" + NSRegularExpression.escapedPattern(for: wrong) + "(?![\\p{Arabic}])",
                with: right, options: .regularExpression)
        }
        return text
    }

    // MARK: - Lists & punctuation

    private func formatLists(_ input: String) -> String {
        var text = input
        let ordinals: [(String, String)] = [
            ("أولاً", "1."), ("اولا", "1."), ("أول شي", "1."), ("اول شي", "1."),
            ("ثانياً", "2."), ("ثانيا", "2."), ("تاني شي", "2."), ("ثاني شي", "2."),
            ("ثالثاً", "3."), ("ثالثا", "3."), ("تالت شي", "3."), ("ثالث شي", "3."),
            ("رابعاً", "4."), ("رابعا", "4."),
        ]
        // Only format as a list if at least two ordinal markers appear.
        let hits = ordinals.filter {
            text.range(of: "(?<![\\p{Arabic}])" + NSRegularExpression.escapedPattern(for: $0.0) + "(?![\\p{Arabic}])",
                       options: .regularExpression) != nil
        }
        guard hits.count >= 2 else { return text }
        for (word, num) in ordinals {
            text = text.replacingOccurrences(
                of: "\\s*،?\\s*(?<![\\p{Arabic}])" + NSRegularExpression.escapedPattern(for: word) + "(?![\\p{Arabic}])\\s*،?\\s*",
                with: "\n\(num) ", options: .regularExpression)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func punctuate(_ input: String) -> String {
        var text = input
        // Greeting takes a comma, not a question mark, before the next clause.
        text = text.replacingOccurrences(of: "السلام عليكم؟", with: "السلام عليكم،")
        // Comma before contrast/reason connectors.
        for connector in ["بس", "لكن", "لأن", "لانو", "لأنه", "عشان", "مشان"] {
            text = text.replacingOccurrences(
                of: "(?<![\\p{Arabic}،])\\s+(?=" + connector + "(?![\\p{Arabic}]))",
                with: "، ", options: .regularExpression)
        }
        // Question mark for question sentences without ending punctuation.
        // Acceptance test 6: polite requests («فيك تبعتلي…؟») are
        // questions and must end with ؟.
        let questionStarters = ["شو", "ليش", "كيف", "وين", "متى", "إيمتى", "ايمتى",
                                "مين", "هل", "قديش", "شقد", "فيك", "فيكي",
                                "ممكن", "بتقدر", "بتقدري", "تقدر", "عندك"]
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Stray ؟ on a statement becomes . (test v2 #2)
        if trimmed.hasSuffix("؟") {
            let fw = trimmed.split(separator: " ").first.map { bare(String($0)) } ?? ""
            if !questionStarters.contains(fw) {
                text = String(trimmed.dropLast()) + "."
                return text
            }
        }
        // Trailing period on a question sentence becomes ؟.
        if trimmed.hasSuffix(".") {
            let firstWord = trimmed.split(separator: " ").first.map { bare(String($0)) } ?? ""
            if questionStarters.contains(firstWord) {
                text = String(trimmed.dropLast()) + "؟"
                return text
            }
        }
        if let last = trimmed.last, !".؟!…:".contains(last) {
            let firstWord = trimmed.split(separator: " ").first.map { bare(String($0)) } ?? ""
            let englishQuestionStarters = ["what", "why", "how", "when", "where",
                                           "who", "can", "could", "do", "does",
                                           "is", "are", "will", "would"]
            if englishQuestionStarters.contains(firstWord.lowercased()) {
                text = trimmed + "?"
            } else if questionStarters.contains(firstWord) || trimmed.contains("؟") == false && firstWord == "هل" {
                text = trimmed + "؟"
            } else if trimmed.count > 12 {
                text = trimmed + "."
            } else {
                text = trimmed
            }
        }
        // Long single-block text: paragraph break after every ~3 sentences.
        let sentences = text.components(separatedBy: ". ")
        if sentences.count >= 5 {
            var out: [String] = []
            for (i, s) in sentences.enumerated() {
                out.append(s)
                if (i + 1) % 3 == 0, i + 1 < sentences.count { out.append("\n") }
            }
            text = out.joined(separator: ". ")
                .replacingOccurrences(of: ". \n. ", with: ".\n\n")
                .replacingOccurrences(of: " \n ", with: "\n\n")
        }
        if let first = text.first, first.isLetter, first.isLowercase,
           first.unicodeScalars.allSatisfy({ $0.value < 128 }) {
            text = first.uppercased() + text.dropFirst()
        }
        return text
    }

    private func normalize(_ input: String) -> String {
        var text = input
        text = text.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: " +([،.؟!؛:])", with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: "([،؛:])([^\\s])", with: "$1 $2", options: .regularExpression)
        text = text.replacingOccurrences(of: "([.؟!])([^\\s\\d])", with: "$1 $2", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
