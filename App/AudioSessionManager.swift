import AVFoundation
import Foundation

/// Owns the background audio session. iOS keyboard extensions cannot use
/// the microphone, so this app keeps an AVAudioEngine running (armed) and
/// the keyboard tells it to start/stop via Darwin notifications. Results
/// are written to the App Group for the keyboard to insert.
final class AudioSessionManager: ObservableObject {
    static let shared = AudioSessionManager()

    @Published var state: SharedStore.State = .idle
    @Published var lastResult: String = ""
    @Published var errorMessage: String?
    @Published var micAuthorized = false

    private let engine = AVAudioEngine()
    private let asr = TinyASR()
    private let queue = DispatchQueue(label: "com.rabee.voicekeyboard.audio", qos: .userInitiated)
    private var samples: [Float] = []
    private var heartbeatTimer: Timer?
    private var partialTimer: Timer?
    private var streamedCount = 0
    private var sessionDeadline: Date?
    private let maxRecordingSeconds = 300.0
    private let sessionTimeout: TimeInterval = 15 * 60

    private init() {
        DarwinNotify.observe(DarwinNotify.startRecording) { [weak self] in
            DispatchQueue.main.async { self?.beginRecording() }
        }
        DarwinNotify.observe(DarwinNotify.stopRecording) { [weak self] in
            DispatchQueue.main.async { self?.stopAndTranscribe() }
        }
    }

    func refreshMicPermission() {
        micAuthorized = AVAudioSession.sharedInstance().recordPermission == .granted
    }

    func requestMicPermission(completion: @escaping (Bool) -> Void) {
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                self?.micAuthorized = granted
                completion(granted)
            }
        }
    }

    /// Arm the background session (engine running, discarding audio) and,
    /// if `recordImmediately`, start capturing right away. The keyboard's
    /// first mic tap opens the app with voicekeyboard://start, which lands
    /// here with recordImmediately = true so no tap is wasted.
    func armSession(recordImmediately: Bool) {
        requestMicPermission { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.fail("لازم تسمح باستخدام المايكروفون من الإعدادات")
                return
            }
            do {
                try self.startEngineIfNeeded()
                self.sessionDeadline = Date().addingTimeInterval(self.sessionTimeout)
                self.startHeartbeat()
                if recordImmediately {
                    self.beginRecording()
                } else {
                    self.setState(.armed)
                }
            } catch {
                self.fail("تعذّر تشغيل جلسة الصوت: \(error.localizedDescription)")
            }
        }
    }

    func endSession() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        SharedStore.heartbeat = nil
        setState(.idle)
    }

    // MARK: - Recording

    func beginRecording() {
        guard engine.isRunning else {
            armSession(recordImmediately: true)
            return
        }
        queue.async {
            self.samples = []
            self.streamedCount = 0
            try? self.asr.beginStream()
        }
        SharedStore.partialText = ""
        sessionDeadline = Date().addingTimeInterval(sessionTimeout)
        setState(.recording)
        partialTimer?.invalidate()
        partialTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            self?.pushPartial()
        }
    }

    private func pushPartial() {
        guard state == .recording else { return }
        queue.async { [weak self] in
            guard let self = self, self.samples.count > self.streamedCount else { return }
            let chunk = Array(self.samples[self.streamedCount...])
            self.streamedCount = self.samples.count
            let partial = self.asr.pushStream(chunk)
            SharedStore.partialText = partial
            DarwinNotify.post(DarwinNotify.stateChanged)
        }
    }

    func stopAndTranscribe() {
        guard state == .recording else { return }
        partialTimer?.invalidate()
        partialTimer = nil
        setState(.transcribing)
        queue.async { [weak self] in
            guard let self = self else { return }
            let rest = self.samples.count > self.streamedCount
                ? Array(self.samples[self.streamedCount...]) : []
            self.samples = []
            self.streamedCount = 0
            do {
                if !rest.isEmpty { _ = self.asr.pushStream(rest) }
                let text = self.asr.finishStream()
                DispatchQueue.main.async {
                    self.lastResult = text
                    SharedStore.resultText = text
                    SharedStore.resultID = UUID().uuidString
                    self.setState(.done)
                    DarwinNotify.post(DarwinNotify.stateChanged)
                    // Stay armed for the next dictation.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        if self.state == .done { self.setState(.armed) }
                    }
                }
            } catch {
                DispatchQueue.main.async { self.fail(error.localizedDescription) }
            }
        }
    }

    // MARK: - Engine

    private func startEngineIfNeeded() throws {
        if engine.isRunning { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetooth])
        try session.setPreferredSampleRate(16000)
        try session.setActive(true)

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                               sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        else {
            throw NSError(domain: "Audio", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "صيغة صوت غير مدعومة"])
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self = self, self.state == .recording else { return }
            let ratio = 16000.0 / inputFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
            guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity)
            else { return }
            var error: NSError?
            var consumed = false
            converter.convert(to: out, error: &error) { _, status in
                if consumed { status.pointee = .noDataNow; return nil }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, let channel = out.floatChannelData?[0] else { return }
            let frames = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
            self.queue.async {
                if Double(self.samples.count) / 16000.0 < self.maxRecordingSeconds {
                    self.samples.append(contentsOf: frames)
                }
            }
        }
        engine.prepare()
        try engine.start()
    }

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        SharedStore.heartbeat = Date()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if let deadline = self.sessionDeadline, Date() > deadline, self.state != .recording {
                self.endSession()
                return
            }
            SharedStore.heartbeat = Date()
        }
    }

    private func setState(_ newState: SharedStore.State) {
        state = newState
        SharedStore.state = newState
        DarwinNotify.post(DarwinNotify.stateChanged)
    }

    private func fail(_ message: String) {
        errorMessage = message
        SharedStore.errorMessage = message
        setState(.error)
    }
}
