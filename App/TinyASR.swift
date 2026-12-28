import Foundation

/// Swift wrapper over the tinyasr C API (file transcription, Arabic model).
/// Models are bundled in the app under Models/ by CI (see Scripts/).
final class TinyASR {
    private var models: OpaquePointer?      // Arabic model (primary)
    private var enModels: OpaquePointer?    // English model (en-es-it-pt)
    private var lid: OpaquePointer?         // tinylid language ID
    /// Last detected language for diagnostics ("ar-Levantine"/"en").
    private(set) var lastDetectedLanguage = "ar-Levantine"

    var isLoaded: Bool { models != nil }

    func loadIfNeeded() throws {
        if models != nil { return }
        guard let modelURL = Bundle.main.url(forResource: "ar", withExtension: "tzf", subdirectory: "Models"),
              let vadURL = Bundle.main.url(forResource: "silero_vad", withExtension: "onnx", subdirectory: "Models")
        else {
            throw NSError(domain: "TinyASR", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "ملفات النموذج غير موجودة داخل التطبيق"])
        }
        var err = [CChar](repeating: 0, count: 512)
        let loaded = tinyasr_load_file(modelURL.path, vadURL.path, &err, err.count)
        guard let loaded = loaded else {
            throw NSError(domain: "TinyASR", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: String(cString: err)])
        }
        models = loaded
        tinyasr_set_threads(loaded, 2)
    }

    private func loadEnglishIfNeeded() {
        if enModels != nil { return }
        guard let modelURL = Bundle.main.url(forResource: "en", withExtension: "tzf", subdirectory: "Models"),
              let vadURL = Bundle.main.url(forResource: "silero_vad", withExtension: "onnx", subdirectory: "Models")
        else { return }
        var err = [CChar](repeating: 0, count: 512)
        if let loaded = tinyasr_load_file(modelURL.path, vadURL.path, &err, err.count) {
            enModels = loaded
            tinyasr_set_threads(loaded, 2)
        }
    }

    private func loadLidIfNeeded() {
        if lid != nil { return }
        guard let url = Bundle.main.url(forResource: "tinylid", withExtension: "bin", subdirectory: "Models"),
              let data = try? Data(contentsOf: url) else { return }
        lid = data.withUnsafeBytes { raw in
            tinylid_load(raw.bindMemory(to: UInt8.self).baseAddress, data.count)
        }
    }

    /// Spoken-language ID (tinylid, ~4MB): Arabic vs English on the
    /// finished recording. Returns "en" only when English is the
    /// likelier candidate; Arabic (his primary) wins ties/uncertainty.
    private func detectEnglish(pcm: [Float]) -> Bool {
        loadLidIfNeeded()
        guard let lid = lid, pcm.count >= 8000 else { return false }
        var lang = [CChar](repeating: 0, count: 32)
        var prob: Float = 0
        let ok = pcm.withUnsafeBufferPointer { buf in
            tinylid_detect(lid, buf.baseAddress, buf.count, "ar,en",
                           &lang, lang.count, &prob)
        }
        guard ok == 1 else { return false }
        let detected = String(cString: lang)
        lastDetectedLanguage = detected == "en" && prob >= 0.5 ? "en" : "ar-Levantine"
        return detected == "en" && prob >= 0.5
    }

    /// Transcribe 16 kHz mono float PCM in [-1, 1]. Runs on the caller's queue.
    func transcribe(pcm: [Float], language: String = "ar-Levantine") throws -> String {
        try loadIfNeeded()
        // English sentence -> English model; Arabic/mixed stays on the
        // Arabic model with English terms context-biased (below), so an
        // English word or two inside Arabic dictation is recognised.
        var language = language
        var models = models
        if language.hasPrefix("ar"), detectEnglish(pcm: pcm) {
            loadEnglishIfNeeded()
            if let en = enModels {
                models = en
                language = "en"
            }
        }
        guard let models = models else { return "" }
        var err = [CChar](repeating: 0, count: 512)
        guard let file = tinyasr_file_new(models, language, 4, &err, err.count) else {
            throw NSError(domain: "TinyASR", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: String(cString: err)])
        }
        defer { tinyasr_file_free(file) }
        if language == "en" {
            tinyasr_file_set_context(file, "HAMS WhatsApp Telegram keyboard Enhance meeting online",
                                     nil, nil, 0)
        } else {
            tinyasr_file_set_context(file, "همسة واتساب كيبورد مايك مكتبة كتاب قراءة WhatsApp Telegram Enhance meeting online computer laptop phone message email file link update download screenshot keyboard mic internet video audio chat group team office school class lesson teacher student homework presentation project task deadline schedule calendar notes folder browser server code backup share check test quiz voice live stream HAMS iPhone Android YouTube Google Wi-Fi",
                                     nil, nil, 0)
        }

        var words: [String] = []
        func drain() {
            while let cstr = tinyasr_file_next(file) {
                let json = String(cString: cstr)
                words.append(contentsOf: Self.parseWords(json))
            }
        }
        // Full-context second pass (beam=4): pad with silence so the VAD
        // closes the first/last segment cleanly, and peak-normalize quiet
        // recordings — both measurably cut word errors vs raw mic level.
        var audio = [Float](repeating: 0, count: 4800) + pcm + [Float](repeating: 0, count: 8000)
        let peak = audio.reduce(Float(0)) { max($0, abs($1)) }
        if peak > 0.01 && peak < 0.9 {
            let gain = min(0.95 / peak, 8)
            audio = audio.map { $0 * gain }
        }
        let chunk = 16000 // 1 second
        var index = 0
        while index < audio.count {
            let end = min(index + chunk, audio.count)
            Array(audio[index..<end]).withUnsafeBufferPointer { buf in
                tinyasr_file_push(file, buf.baseAddress, buf.count)
            }
            drain()
            index = end
        }
        tinyasr_file_finish(file)
        drain()
        return EnglishTerms.correct(words.joined(separator: " ")
            .replacingOccurrences(of: " +([،.؟!؛:])", with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parseWords(_ json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return array.compactMap { $0["text"] as? String }
    }

    // MARK: - Streaming (live preview while dictating)
    private var streamFile: OpaquePointer?
    private var streamWords: [String] = []

    func beginStream(language: String = "ar-Levantine") throws {
        try loadIfNeeded()
        guard let models = models else { return }
        var err = [CChar](repeating: 0, count: 512)
        streamFile = tinyasr_file_new(models, language, 4, &err, err.count)
        if let streamFile = streamFile {
            tinyasr_file_set_context(streamFile, "همسة واتساب كيبورد مايك مكتبة كتاب قراءة WhatsApp Telegram Enhance meeting online computer laptop phone message email file link update download screenshot keyboard mic internet video audio chat group team office school class lesson teacher student homework presentation project task deadline schedule calendar notes folder browser server code backup share check test quiz voice live stream HAMS iPhone Android YouTube Google Wi-Fi", nil, nil, 0)
        }
        streamWords = []
    }
    /// Push new samples; returns the partial transcript so far.
    func pushStream(_ pcm: [Float]) -> String {
        guard let file = streamFile, !pcm.isEmpty else { return partialSoFar }
        pcm.withUnsafeBufferPointer { buf in
            tinyasr_file_push(file, buf.baseAddress, buf.count)
        }
        drainStream()
        return partialSoFar
    }
    func finishStream() -> String {
        guard let file = streamFile else { return partialSoFar }
        tinyasr_file_finish(file)
        drainStream()
        tinyasr_file_free(file)
        streamFile = nil
        return partialSoFar
    }
    private var partialSoFar: String {
        EnglishTerms.correct(streamWords.joined(separator: " ")
            .replacingOccurrences(of: " +([،.؟!؛:])", with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }
    private func drainStream() {
        guard let file = streamFile else { return }
        while let cstr = tinyasr_file_next(file) {
            streamWords.append(contentsOf: Self.parseWords(String(cString: cstr)))
        }
    }

    deinit {
        if let models = models { tinyasr_free(models) }
        if let enModels = enModels { tinyasr_free(enModels) }
        if let lid = lid { tinylid_free(lid) }
    }
}
