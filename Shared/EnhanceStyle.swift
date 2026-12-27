import Foundation

/// Telegram-style Ai styles (Rabee screenshot, 2026-12-27): All Styles
/// menu with Translate English, Voice, Formal, Corp, Tribal, Short,
/// Biblical, Viking, Zen and Enhance. Each style is a prompt variant
/// on the same on-device LLM; Enhance is the default (restructure the
/// idea, preserve meaning + Levantine dialect).
enum EnhanceStyle: String, CaseIterable {
    case enhance, translateEnglish, voice, formal, corp, short, zen
    case tribal, biblical, viking

    var title: String {
        switch self {
        case .enhance: return "Enhance"
        case .translateEnglish: return "Translate English"
        case .voice: return "Voice"
        case .formal: return "Formal"
        case .corp: return "Corp"
        case .short: return "Short"
        case .zen: return "Zen"
        case .tribal: return "Tribal"
        case .biblical: return "Biblical"
        case .viking: return "Viking"
        }
    }

    var symbol: String {
        switch self {
        case .enhance: return "sparkles"
        case .translateEnglish: return "character.bubble"
        case .voice: return "mic"
        case .formal: return "text.book.closed"
        case .corp: return "briefcase"
        case .short: return "scissors"
        case .zen: return "leaf"
        case .tribal: return "flame"
        case .biblical: return "book"
        case .viking: return "shield"
        }
    }

    /// Style instruction appended to (or overriding parts of) the base
    /// prompt. Dialect preservation applies unless the style itself
    /// asks for formal/corporate/English output.
    var instruction: String {
        switch self {
        case .enhance:
            return "الأسلوب: Enhance — أعد صياغة الفكرة وترتيبها بشكل أوضح وأفضل، مع الحفاظ الكامل على المعنى واللهجة الشامية."
        case .translateEnglish:
            return "الأسلوب: Translate English — ترجم النص إلى إنجليزية طبيعية واضحة، مع الحفاظ على المعنى والنبرة. أخرج الترجمة الإنجليزية فقط، بدون أي عربي."
        case .voice:
            return "الأسلوب: Voice — حافظ على صوت المستخدم المنطوق كما هو قدر الإمكان: نفس الكلمات واللهجة والنبرة، فقط نظّف التكرار والحشو وعلامات الترقيم وصحّح أخطاء السماع من السياق. لا تعيد الصياغة."
        case .formal:
            return "الأسلوب: Formal — أعد صياغة النص بعربية فصحى رسمية مهذبة، مع الحفاظ على المعنى كاملاً وترتيب الفكرة بوضوح."
        case .corp:
            return "الأسلوب: Corp — أعد صياغة النص بأسلوب مهني مناسب لبيئة العمل والبريد الرسمي، واضح ومباشر، مع الحفاظ على المعنى."
        case .short:
            return "الأسلوب: Short — اختصر النص إلى أقصر صياغة ممكنة تحمل الفكرة الأساسية فقط، بدون أي حشو، مع الحفاظ على اللهجة إن كان النص عربياً."
        case .zen:
            return "الأسلوب: Zen — أعد صياغة النص بهدوء وبساطة وصفاء، جمل قصيرة مريحة، مع الحفاظ على المعنى واللهجة."
        case .tribal:
            return "الأسلوب: Tribal — أعد صياغة النص بروح قبلية حماسية خفيفة الظل، مع الحفاظ على المعنى الأصلي واضحاً."
        case .biblical:
            return "الأسلوب: Biblical — أعد صياغة النص بلغة عربية فصيحة مهيبة على نمط النصوص القديمة، مع الحفاظ على المعنى واضحاً."
        case .viking:
            return "الأسلوب: Viking — أعد صياغة النص بروح محارب فايكنغ حماسية خفيفة الظل، مع الحفاظ على المعنى الأصلي واضحاً."
        }
    }

    /// Whether the short-text content-loss guard applies (Short and
    /// Translate legitimately change length a lot).
    var allowsLengthChange: Bool {
        self == .short || self == .translateEnglish
    }
}
