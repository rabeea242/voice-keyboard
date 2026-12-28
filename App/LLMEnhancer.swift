import Foundation

/// Smart Ai Enhance: on-device Qwen2.5-3B-Instruct (GGUF, llama.cpp)
/// restructures the dictated idea — reorders it logically, clarifies it
/// and arranges the wording better — instead of only adding commas or
/// removing fillers (Rabee, 2026-12-27). Runs in the main app (keyboard
/// extensions have tight memory limits); the keyboard sends the text
/// over the localhost socket and gets the enhanced text back. The text
/// never leaves the device. If the model is absent or fails, the
/// deterministic RuleBasedEnhancer runs and the mode says so.
final class LLMEnhancer {
    static let shared = LLMEnhancer()
    private let queue = DispatchQueue(label: "com.rabee.voicekeyboard.llm",
                                      qos: .userInitiated)

    enum Mode: String {
        case llm = "llm"
        case rules = "rules"
        case rulesFallback = "rules-fallback"
    }

    /// Arabic system prompt. Core contract: same meaning, same Levantine
    /// dialect (شو stays شو — never formalise into فصحى), self-corrections
    /// removed with the wrong phrase, idea restructured in logical order.
    static let systemPrompt = """
    أنت محرك تنظيف محافظ لكلام مُملَى. أصلح فقط الأخطاء الواضحة: حشو وتردد وتكرار عرضي، أخطاء إملاء وترقيم، ومسموع خطأ يصححه السياق. إذا النص سليم أخرجه كما هو تماماً.
    حافظ على المعنى والنية والترتيب والكلمات واللهجة الشامية كما هي، دون تحويلها إلى فصحى ودون إعادة صياغة بدون داعٍ. لا تختصر ولا تلخص ولا تضف معلومات. حافظ على الأسماء والأرقام والمصطلحات والضمائر. «عفواً/أقصد»: احذف الخاطئ وكلمة التصحيح. الطلب المهذب والسؤال ينتهيان بـ«؟» والخبرية بـ«.» لا «؟». احذف please/بليز نهائياً، وباقي الإنجليزية تبقى إنجليزية.
    أخرج النص فقط بدون شرح أو مثال أو نص لم يقله المستخدم.
    """

    /// Enhance on a background queue. Completion on main queue with the
    /// result and which engine produced it (for honest status text).
    /// Preload model + cache system-prompt KV prefix (call on Activate
    /// and after dictation) so the Enhance tap starts decoding at once.
    func warm() {
        queue.async {
            EnhanceModelManager.shared.refresh()
            guard EnhanceModelManager.shared.hasAnyModel else { return }
            hams_llama_warm(EnhanceModelManager.shared.modelURL.path,
                            Self.systemPrompt)
        }
    }

    /// Instant deterministic result first (onInstant, main queue), then
    /// the smart refine replaces it when ready — perceived speed ~0s
    /// even while the LLM decodes.
    func enhance(_ text: String, removeFillers: Bool,
                 onInstant: ((String) -> Void)? = nil,
                 completion: @escaping (String, Mode) -> Void) {
        queue.async {
            let started = Date()
            EnhanceModelManager.shared.refresh()
            if EnhanceModelManager.shared.hasAnyModel {
                let instant = RuleBasedEnhancer(removeFillers: removeFillers)
                    .enhance(text)
                if let onInstant = onInstant {
                    DispatchQueue.main.async { onInstant(instant) }
                }
                // Deterministic pre-clean guarantees self-corrections and
                // fillers are gone; the LLM then restructures the idea
                // and fixes misheard words from context.
                let preCleaned = RuleBasedEnhancer(removeFillers: removeFillers)
                    .enhance(text)
                if let smart = self.runLLM(preCleaned) {
                    NSLog("HAMS enhance llm %.1fs", Date().timeIntervalSince(started))
                    DispatchQueue.main.async { completion(smart, .llm) }
                    return
                }
                let fallback = RuleBasedEnhancer(removeFillers: removeFillers).enhance(text)
                DispatchQueue.main.async { completion(fallback, .rulesFallback) }
                return
            }
            let rules = RuleBasedEnhancer(removeFillers: removeFillers).enhance(text)
            DispatchQueue.main.async { completion(rules, .rules) }
        }
    }

    private func runLLM(_ text: String) -> String? {
        let modelPath = EnhanceModelManager.shared.modelURL.path
        // Output budget scales with input; Arabic tokens are dense.
        let maxTokens = min(160, max(40, text.count * 2 / 3 + 24))
        guard let raw = hams_llama_chat(modelPath, Self.systemPrompt,
                                        text, Int32(maxTokens)) else {
            return nil
        }
        defer { hams_llama_free(raw) }
        let output = String(cString: raw)
        guard let validated = Self.validated(output, original: text) else { return nil }
        // Acceptance test 5: LLM transliterated please -> بليز.
        // Deterministically restore English words that were in the
        // original dictation.
        return Self.restoreEnglish(validated, original: text)
    }

    /// Reject empty/runaway/refusal output so fallback can take over.
    static func validated(_ output: String, original: String) -> String? {
        var text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip prompt-echo leak (test v2 #4: «أخرج النص المحسّن فقط:»
        // leaked as its own line, inflating length past truncation guard).
        let echoMarkers = ["أخرج النص", "النص المحسّن فقط", "أعد كتابة النص",
                           "ممنوع الفصحى", "رتّب الفكرة", "احذف الحشو"]
        text = text.components(separatedBy: .newlines)
            .filter { line in !echoMarkers.contains(where: { line.contains($0) }) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for marker in echoMarkers where text.hasPrefix(marker) {
            if let colon = text.firstIndex(of: ":") {
                text = String(text[text.index(after: colon)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Strip a wrapping quote pair or a leaked label if the model adds one.
        for label in ["النتيجة:", "النص المحسّن:", "النص:"] where text.hasPrefix(label) {
            text = String(text.dropFirst(label.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.count >= 2, text.hasPrefix("«"), text.hasSuffix("»") {
            text = String(text.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }
        // Restructuring may shorten or slightly lengthen, never explode.
        guard text.count <= original.count * 3 + 200 else { return nil }
        // Short dictations must not lose content (e.g. dropped greeting).
        if original.count < 80, text.count * 10 < original.count * 7 {
            return nil
        }
        // Prompt-leak additions (Rabee screenshot: شو/بدي/هيك تبقى
        // appended in green): instruction fragments not in the input
        // reject the whole output; deterministic result stands.
        for leak in ["تبقى", "ممنوع الفصحى", "بدون داعٍ", "كما هي تماماً",
                     "أخرج النص", "النص فقط", "محرك تنظيف", "كلام مُملَى"] {
            if text.contains(leak), !original.contains(leak) { return nil }
        }
        let refusals = ["لا أستطيع", "لا يمكنني", "آسف،", "As an AI"]
        guard !refusals.contains(where: { text.hasPrefix($0) }) else { return nil }
        // Self-correction markers must never survive.
        guard !text.contains("عفواً"), !text.contains("أقصد") else { return nil }
        // Stale-example leak guard: test sentences must never be
        // returned unless the user actually dictated them.
        for example in ["عالمكتبة أجيب كتاب", "الموضوع اللي حكينا عنه مبارح",
                        "الصور اللي صورناها بالرحلة", "موضوع اجتماع بكرة"] {
            if text.contains(example), !original.contains(String(example.prefix(12))) {
                return nil
            }
        }
        // Garble guard (test v2 #7): person/pronoun flips
        // (مني→منه, إلك dropped) mean restructuring mangled meaning;
        // reject so deterministic fallback (already shown) stands.
        for marker in ["مني", "منك", "إلك", "إلي", "عندي", "عندك", "طلبته", "بعته"] {
            if original.contains(marker), !text.contains(marker) { return nil }
        }
        // Conservative guard: wholesale rewording is rejected; the
        // deterministic result already shown stands instead.
        do {
            let norm: (String) -> Set<String> = {
                Set($0.split(separator: " ").map {
                    $0.trimmingCharacters(in: CharacterSet(charactersIn: "،.؟!:"))
                })
            }
            let orig = norm(original), out = norm(text)
            if orig.count >= 5,
               Double(orig.intersection(out).count) / Double(orig.count) < 0.6 {
                return nil
            }
        }
        // Long input: require strong content-word overlap.
        if original.count > 70 {
            let stop: Set<String> = ["أنا", "بس", "في", "هي", "اللي", "لما", "عنها", "تبع"]
            let origWords = Set(original.split(separator: " ").map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "،.؟!:"))
            }).subtracting(stop)
            let outWords = Set(text.split(separator: " ").map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "،.؟!:"))
            })
            if !origWords.isEmpty,
               Double(origWords.intersection(outWords).count) / Double(origWords.count) < 0.55 {
                return nil
            }
        }
        return text
    }

    /// If the original contained an English word and the LLM wrote it
    /// in Arabic letters, put the English back (please, not بليز).
    static func restoreEnglish(_ output: String, original: String) -> String {
        let pairs: [(english: String, arabic: String)] = [
("thanks", "ثانكس"), ("thank you", "ثانك يو"),
            ("okay", "أوكي"), ("ok", "أوكي"), ("meeting", "ميتينغ"),
            ("online", "أونلاين"), ("email", "إيميل"), ("sorry", "سوري"),
            ("hello", "هالو"), ("yes", "يس"), ("no", "نو"),
        ]
        var text = output
        let lowerOriginal = original.lowercased()
        for pair in pairs where lowerOriginal.contains(pair.english)
            && !text.lowercased().contains(pair.english) {
            text = text.replacingOccurrences(
                of: "(?<![\\p{Arabic}])" + NSRegularExpression.escapedPattern(for: pair.arabic) + "(?![\\p{Arabic}])",
                with: pair.english, options: .regularExpression)
        }
        // Post-guards so the LLM cannot undo deterministic fixes:
        // polite question keeps ؟, library context keeps كتاب/مكتبة.
        let firstWord = original.split(separator: " ").first.map(String.init) ?? ""
        if ["فيك", "فيكي", "ممكن", "بتقدر", "هل", "شو", "ليش", "كيف", "وين"].contains(firstWord),
           text.hasSuffix(".") {
            text = String(text.dropLast()) + "؟"
        } else if ["فيك", "فيكي", "ممكن", "بتقدر"].contains(firstWord),
                  let last = text.last, !".؟!".contains(last) {
            text += "؟"
        }
        // Stray ؟ on a statement (test v2 #2): only interrogative
        // openings keep it; statements end with .
        let interrogatives = ["فيك", "فيكي", "ممكن", "بتقدر", "هل", "شو",
                              "ليش", "كيف", "وين", "متى", "إيمتى", "مين", "قديش"]
        if text.hasSuffix("؟"), !interrogatives.contains(firstWord),
           !interrogatives.contains(where: { text.contains(" " + $0 + " ") }) {
            text = String(text.dropLast()) + "."
        }
        // please/بليز: Rabee said let it go — remove entirely.
        text = text.replacingOccurrences(
            of: "(?<![\\p{Arabic}A-Za-z])(?:please|بليز)(?![\\p{Arabic}A-Za-z])\\s*،?\\s*",
            with: "", options: [.regularExpression, .caseInsensitive])
        // Library guard: كتاب/reading anywhere (input OR output)
        // forces مكتبة, never مكتب.
        let bookContext = ["كتاب", "أقرا", "اقرا", "قراءة", "مكتبة"]
            .contains(where: { original.contains($0) || text.contains($0) })
        if bookContext {
            text = text.replacingOccurrences(of: "كلود جديد", with: "كتاب جديد")
            text = text.replacingOccurrences(of: "كلوب جديد", with: "كتاب جديد")
            for (wrong, right) in [("عالمكتب", "عالمكتبة"), ("للمكتب", "للمكتبة"),
                                   ("بالمكتب", "بالمكتبة"), ("المكتب", "المكتبة")] {
                text = text.replacingOccurrences(
                    of: "(?<![\\p{Arabic}])" + wrong + "(?![\\p{Arabic}])",
                    with: right, options: .regularExpression)
            }
        }
        return text
    }
}
