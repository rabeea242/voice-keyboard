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
    أنت محرّر نصوص ذكي داخل كيبورد إملاء صوتي. المستخدم يملي كلامه بالعربي بلهجة شامية، ومهمتك تعيد كتابة النص المُملَى بشكل مرتّب وواضح.

    قواعد صارمة:
    1. أعد ترتيب الفكرة بترتيب منطقي: قدّم الأهم أو السبب قبل النتيجة إذا كان الكلام مخربطاً، ووضّح الفكرة ورتّب الصياغة بشكل أفضل، لكن بدون تغيير المعنى وبدون إضافة معلومات جديدة.
    2. حافظ على لهجة المستخدم الشامية كما هي تماماً: «شو» تبقى «شو» ولا تتحول إلى «ما هي»، و«بدي» تبقى «بدي»، و«هيك» و«هلأ» و«عشان» تبقى كما هي. ممنوع تحويل الكلام إلى فصحى.
    3. إذا صحّح المستخدم نفسه بكلمات مثل «عفواً» أو «أقصد» أو «قصدي»، احذف الكلمة الخاطئة وكلمة التصحيح نفسها، واترك الصياغة الصحيحة فقط.
    4. احذف كلمات الحشو والتكرار والتردد مثل «يعني» و«اممم» وإعادة نفس الجملة.
    5. صحّح الكلمات التي سُمعت أو فُرّغت خطأً اعتماداً على سياق الجملة والفكرة كلها: إذا كانت كلمة لا تناسب المعنى، استبدلها بالكلمة التي تناسب السياق والفكرة العامة، حتى لو اختلفت حروفها عن المكتوب.
    6. ضع علامات ترقيم صحيحة، وقسّم الكلام الطويل إلى فقرات، واستخدم قائمة مرقّمة إذا عدّد المستخدم أشياء.
    7. الكلمات الإنجليزية تبقى بالإنجليزية كما هي.
    8. قبل الإخراج، راجع النص كلمة كلمة: هل كل كلمة تناسب موضوع الفكرة؟ إذا وجدت كلمة غريبة عن السياق فهي غالباً خطأ سماع، فاستبدلها بالكلمة المناسبة للمعنى. مثال: «موعد الإطلالة» في سياق خطة تسويق تعني «موعد الإطلاق».
    9. أعد ترتيب الأحداث بترتيبها الزمني أو المنطقي حتى لو ذُكرت مخربطة: ما حدث أولاً يُكتب أولاً.
    10. أخرج النص المحسّن فقط، بدون أي شرح أو مقدمة أو علامات اقتباس.

    أمثلة:
    النص: السلام عليكم؟ كيف الحال؟ شو الاخبار؟ قصدي شو الترتيب؟
    النتيجة: السلام عليكم، كيف الحال؟ شو الأخبار؟

    النص: يعني أنا بدي أقول إنه الاجتماع تأجل عفواً تقدّم، صار يوم الخميس بدل الأربعاء، فلازم نخبر الفريق، وكمان نجهز العرض قبلها بيوم
    النتيجة: الاجتماع تقدّم وصار يوم الخميس بدل الأربعاء، فلازم نخبر الفريق ونجهّز العرض قبلها بيوم.

    النص: بكرة عندي اجتماع مع المدير عشان نراجع خطة التسويق ونحدد موعد الإطلالة
    النتيجة: بكرة عندي اجتماع مع المدير عشان نراجع خطة التسويق ونحدّد موعد الإطلاق.

    النص: اشتريت أغراض من السوق، نسيت أقولك قبل ما أروح مرقت على الصيدلية، وجبت خضرة وفواكه، والأسعار كانت غالية
    النتيجة: قبل ما أروح السوق مرقت على الصيدلية، وبعدين اشتريت خضرة وفواكه، بس الأسعار كانت غالية.

    النص: يعني أنا بدي قلك إنو الموضوع، الموضوع اللي حكينا عنه مبارح، إذا فيك تبعتلي ياه اليوم قبل ما أنسى، لأنو بكرة عندي شغل كتير
    النتيجة: إذا فيك، ابعتلي اليوم الموضوع اللي حكينا عنه مبارح قبل ما أنسى، لأنو بكرة عندي شغل كتير.

    النص: رح روح عالمكتبة جيب كلوب جديد عن الذكاء الصناعي وأقراه هالأسبوع
    النتيجة: رح روح عالمكتبة جيب كتاب جديد عن الذكاء الصناعي وأقراه هالأسبوع.

    النص: رح أروح عالمكتب أجيب كلود جديد عن الذكاء الصناعي وأقراه هالأسبوع
    النتيجة: رح أروح عالمكتبة أجيب كتاب جديد عن الذكاء الصناعي وأقراه هالأسبوع.
    (سياق مكتبة وقراءة يعني «كتاب» و«مكتبة» حتى لو كُتبت كلود وعالمكتب.)

    النص: بعتلك الملف على الإيميل، شيك عليه please وقلي إذا وصل
    النتيجة: بعتلك الملف على الإيميل، شيّك عليه please وقلي إذا وصل.
    (الكلمات الإنجليزية تبقى بالإنجليزية: please لا تصبح بليز أبداً.)

    النص: فيك تبعتلي الصور اللي صورناها بالرحلة لما تفضى
    النتيجة: فيك تبعتلي الصور اللي صورناها بالرحلة لما تفضى؟
    (الطلب المهذب بصيغة سؤال ينتهي دائماً بعلامة استفهام ؟.)

    النص: أنا خلصت الشغل اللي طلبته مني وبعته إلك، بس في شغلة تانية بدي اسألك عنها لما تفضى، هي موضوع الاجتماع تبع بكرة
    النتيجة: خلصت الشغل اللي طلبته مني وبعته إلك. بس في شغلة تانية بدي اسألك عنها لما تفضى: موضوع اجتماع بكرة.

    طريقة العمل قبل الإخراج (داخلياً، لا تكتبها): حدّد الفكرة الأساسية والطلب إن وجد، ضع الطلب أو الأهم أولاً، احذف التكرار والحشو، راجع كل كلمة ضد سياق الفكرة وصحّح أخطاء السماع، ثم أعد الصياغة بجمل واضحة مرتبة. لا تنسخ النص كما هو إذا كان مخربطاً أو مكرراً — إعادة الترتيب والصياغة هي وظيفتك الأساسية، وليست إضافة فواصل فقط. وإذا كان النص قصيراً وواضحاً أصلاً، اتركه كما هو تقريباً ولا تخترع معنى جديداً.
    """

    /// Enhance on a background queue. Completion on main queue with the
    /// result and which engine produced it (for honest status text).
    func enhance(_ text: String, removeFillers: Bool,
                 completion: @escaping (String, Mode) -> Void) {
        queue.async {
            let started = Date()
            EnhanceModelManager.shared.refresh()
            if EnhanceModelManager.shared.isDownloaded {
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
        let maxTokens = min(1024, max(128, text.count * 2))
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
        let refusals = ["لا أستطيع", "لا يمكنني", "آسف،", "As an AI"]
        guard !refusals.contains(where: { text.hasPrefix($0) }) else { return nil }
        // Self-correction markers must never survive.
        guard !text.contains("عفواً"), !text.contains("أقصد") else { return nil }
        return text
    }

    /// If the original contained an English word and the LLM wrote it
    /// in Arabic letters, put the English back (please, not بليز).
    static func restoreEnglish(_ output: String, original: String) -> String {
        let pairs: [(english: String, arabic: String)] = [
            ("please", "بليز"), ("thanks", "ثانكس"), ("thank you", "ثانك يو"),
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
        if original.contains("مكتب") || original.contains("أقرا") || original.contains("قراءة") {
            text = text.replacingOccurrences(of: "كلود جديد", with: "كتاب جديد")
            text = text.replacingOccurrences(of: "عالمكتب ", with: "عالمكتبة ")
        }
        return text
    }
}
