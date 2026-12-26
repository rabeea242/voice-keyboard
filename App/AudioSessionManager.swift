import AVFoundation
import Foundation
import UIKit

/// Owns the background audio session. iOS keyboard extensions cannot use
/// the microphone, so this app keeps an AVAudioEngine running (armed) and
/// the keyboard commands it over a localhost socket (LocalChannel), with
/// Darwin notifications + App Group state as a fallback. Dictation itself
/// happens while the user stays in WhatsApp; this app is opened only once
/// to activate a session, then it sends the user straight back.
final class AudioSessionManager: ObservableObject {
    static let shared = AudioSessionManager()

    @Published var state: SharedStore.State = .idle
    @Published var lastResult: String = ""
    @Published var partialText: String = ""
    @Published var errorMessage: String?
    @Published var micAuthorized = false
    @Published var sessionDeadline: Date?
    /// Default ON (user preference): mic/session closes after each
    /// dictation. OFF = long pre-armed session (up to 4 hours).
    @Published var closeAfterDictation: Bool {
        didSet { UserDefaults.standard.set(closeAfterDictation, forKey: "vk.closeAfterDictation") }
    }
    /// Which WhatsApp to return to after the brief activation flash.
    /// "regular" (default) or "business". Bare whatsapp:// is claimed by
    /// both apps and iOS picked Business on-device, so regular uses the
    /// documented whatsapp://app action; Business has its own scheme.
    @Published var returnTarget: String {
        didSet { UserDefaults.standard.set(returnTarget, forKey: "vk.returnTarget") }
    }
    /// Keep-alive (default ON): after a dictation the mic closes but the
    /// app stays alive in the background playing silence (background
    /// audio mode, NO orange mic dot), so the next dictation starts from
    /// the keyboard over the socket with no app transition at all.
    /// Renewed per dictation; expires after keepAliveMinutes.
    /// How to open regular WhatsApp on return. Both WhatsApp and WhatsApp
    /// Business claim the whatsapp:// scheme and iOS picks Business, so
    /// the universal link (api.whatsapp.com) is the default route; the
    /// in-app test buttons let the user verify on his own phone and pick
    /// whichever candidate actually opens regular WhatsApp there.
    @Published var returnMethod: String {
        didSet { UserDefaults.standard.set(returnMethod, forKey: "vk.returnMethod") }
    }
    @Published var keepAliveEnabled: Bool {
        didSet { UserDefaults.standard.set(keepAliveEnabled, forKey: "vk.keepAlive") }
    }
    @Published var keepAliveMinutes: Int {
        didSet { UserDefaults.standard.set(keepAliveMinutes, forKey: "vk.keepAliveMinutes") }
    }

    private let engine = AVAudioEngine()
    private let silentPlayer = AVAudioPlayerNode()
    private var silentPlayerAttached = false
    private var inKeepAlive = false
    private let asr = TinyASR()
    private var audioConverter: AVAudioConverter?
    @Published var lastReturnAttempt: String = ""
    @Published var sessionAliveSince: Date?
    @Published var lastEvent: String = "—"
    @Published var lastDisconnect: String = "—"
    private var tapInstalled = false
    private let queue = DispatchQueue(label: "com.rabee.voicekeyboard.audio", qos: .userInitiated)
    private let channel = LocalChannelServer()
    private var samples: [Float] = []
    private var heartbeatTimer: DispatchSourceTimer?
    private var partialTimer: DispatchSourceTimer?
    private var lastSnapshotPartialAt = Date.distantPast
    private var streamedCount = 0
    private let maxRecordingSeconds = 300.0
    /// Long-session mode: armed up to 4 hours, renewed on every dictation.
    /// Per-dictation mode (default): short safety deadline only, and the
    /// session closes right after the result is inserted.
    private var sessionTimeout: TimeInterval { closeAfterDictation ? TimeInterval(keepAliveMinutes * 60) : 4 * 60 * 60 }
    private var closeTimer: Timer?

    /// Result not yet acknowledged by the keyboard; resent in snapshots
    /// so a reconnecting keyboard still inserts it exactly once.
    private var pendingResult: (text: String, id: String)?

    private let flagLock = NSLock()
    private var recordingFlag = false
    private var isRecordingNow: Bool {
        flagLock.lock(); defer { flagLock.unlock() }
        return recordingFlag
    }

    private init() {
        closeAfterDictation = UserDefaults.standard.object(forKey: "vk.closeAfterDictation") as? Bool ?? true
        // v0.3.2: a persisted return target from the old picker could
        // still say "telegram" and send him to the wrong app. Purge it:
        // return is ALWAYS regular WhatsApp (keep-alive normally means
        // no return happens at all).
        UserDefaults.standard.removeObject(forKey: "vk.returnTarget")
        UserDefaults.standard.removeObject(forKey: "vk.returnMethod")
        returnTarget = "regular"
        returnMethod = "consumer"
        keepAliveEnabled = UserDefaults.standard.object(forKey: "vk.keepAlive") as? Bool ?? true
        keepAliveMinutes = 12 * 60 // automatic return: keep-alive all day, renewed per dictation
        DarwinNotify.observe(DarwinNotify.startRecording) { [weak self] in
            DispatchQueue.main.async { self?.beginRecording() }
        }
        DarwinNotify.observe(DarwinNotify.stopRecording) { [weak self] in
            DispatchQueue.main.async { self?.stopAndTranscribe() }
        }
        channel.onCommand = { [weak self] message in
            DispatchQueue.main.async { self?.handle(message) }
        }
        channel.onClientConnected = { [weak self] in
            DispatchQueue.main.async {
                self?.lastEvent = "Keyboard connected \(Self.timeString())"
                self?.sendSnapshot()
            }
        }
        channel.onClientDisconnected = { [weak self] reason in
            DispatchQueue.main.async {
                self?.lastDisconnect = "\(reason) \(Self.timeString())"
            }
        }
    }

    static func timeString() -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }

    private func handle(_ message: ChannelMessage) {
        switch message.type {
        case "command":
            switch message.command {
            case "start": lastEvent = "Start command via socket \(Self.timeString())"; beginRecording()
            case "stop": stopAndTranscribe()
            case "cancel": cancelRecording()
            case "ping": sendSnapshot()
            default: break
            }
        case "ack":
            if let id = message.id, pendingResult?.id == id {
                pendingResult = nil
                SharedStore.clearResult()
                if closeAfterDictation && state != .recording && state != .transcribing {
                    // Text is inserted in WhatsApp: close mic + session.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self = self, self.state != .recording else { return }
                        if self.keepAliveEnabled { self.enterKeepAlive() } else { self.endSession() }
                    }
                }
            }
        default:
            break
        }
    }

    private func sendSnapshot() {
        channel.broadcast(ChannelMessage(
            type: "state",
            state: state.rawValue,
            text: state == .recording ? partialText : nil,
            id: nil,
            removeFillers: SharedStore.enhanceRemoveFillers))
        if let pending = pendingResult {
            channel.broadcast(ChannelMessage(type: "result",
                                             state: state.rawValue,
                                             text: pending.text,
                                             id: pending.id))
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

    /// Activate the background session, then immediately return the user
    /// to WhatsApp. Per-dictation flow passes recordImmediately = true:
    /// recording starts here, the user speaks in WhatsApp, stops from the
    /// keyboard, and the session closes after the text is inserted.
    func armSession(returnToWhatsApp: Bool, recordImmediately: Bool = false) {
        requestMicPermission { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.fail("لازم تسمح باستخدام المايكروفون من الإعدادات")
                return
            }
            do {
                try self.startEngineIfNeeded()
                self.renewDeadline()
                self.startHeartbeat()
                self.channel.start()
                if recordImmediately {
                    self.beginRecording()
                } else if self.state != .recording && self.state != .transcribing {
                    if self.keepAliveEnabled { self.enterKeepAlive() } else { self.setState(.armed) }
                }
                if returnToWhatsApp {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        self?.openReturnApp()
                    }
                }
            } catch {
                self.fail("تعذّر تشغيل جلسة الصوت: \(error.localizedDescription)")
            }
        }
    }

    /// Open the chosen WhatsApp, trying candidate URLs in order.
    /// Opening the app lands on its last open conversation; iOS offers
    /// no generic "return to previous app/conversation" API.
    private func openReturnApp() {
        // iOS gives keyboards no legitimate way to learn the host app,
        // so the user picks the return app in settings (default regular
        // WhatsApp). Opening it lands on its last open conversation.
        // Always regular WhatsApp — never Telegram/Business/Notes.
        let candidates = ["whatsapp-consumer://app", "whatsapp-consumer://",
                          "https://api.whatsapp.com/", "whatsapp://app"]
        func tryNext(_ index: Int) {
            guard index < candidates.count, let url = URL(string: candidates[index]) else {
                // Never strand the user silently: stay in the app, show
                // what failed; recording (if started) keeps running and
                // the big return button in the UI remains available.
                DispatchQueue.main.async { [weak self] in
                    self?.lastReturnAttempt = "Automatic return failed — recording is running, switch back to WhatsApp manually"
                    self?.errorMessage = self?.lastReturnAttempt
                }
                return
            }
            // Skip schemes no installed app claims (e.g. an unregistered
            // whatsapp-consumer) instead of opening into the void.
            if url.scheme != "https", !UIApplication.shared.canOpenURL(url) {
                tryNext(index + 1); return
            }
            let options: [UIApplication.OpenExternalURLOptionsKey: Any] =
                url.scheme == "https" ? [.universalLinksOnly: true] : [:]
            UIApplication.shared.open(url, options: options) { [weak self] success in
                DispatchQueue.main.async {
                    self?.lastReturnAttempt = success
                        ? "Returned via \(candidates[index])"
                        : "Failed \(candidates[index]), trying next"
                    if !success { tryNext(index + 1) }
                }
            }
        }
        tryNext(0)
    }

    /// In-app return-route test: open one candidate URL so the user can
    /// see which app it lands in on his phone, then pick that method.
    func testReturnURL(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        let options: [UIApplication.OpenExternalURLOptionsKey: Any] =
            url.scheme == "https" ? [.universalLinksOnly: true] : [:]
        UIApplication.shared.open(url, options: options) { success in
            if !success {
                // Universal link not claimed: fall back to plain open so
                // the test still shows where it goes.
                DispatchQueue.main.async {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
            }
        }
    }

    func endSession() {
        closeTimer?.invalidate()
        closeTimer = nil
        partialTimer?.cancel()
        partialTimer = nil
        channel.broadcast(ChannelMessage(type: "state", state: SharedStore.State.idle.rawValue))
        channel.stop()
        inKeepAlive = false
        silentPlayer.stop()
        engine.inputNode.removeTap(onBus: 0); tapInstalled = false
        engine.stop()
        sessionAliveSince = nil
        lastEvent = "Session ended \(Self.timeString())"
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        sessionDeadline = nil
        partialText = ""
        SharedStore.heartbeat = nil
        SharedStore.partialText = ""
        setState(.idle)
    }

    /// Mic closed, silent audio keeps the app alive in background so the
    /// keyboard can start the next dictation with no transition.
    private func enterKeepAlive() {
        partialTimer?.cancel(); partialTimer = nil
        // v0.3.2: do NOT stop/restart the engine or switch category.
        // The old code stopped the engine, switched to .playback and
        // scheduled a 44.1kHz mono silent buffer into a player connected
        // at the mixer's format — a format mismatch that can kill the
        // session, so the next mic tap had to reopen the app. Now: keep
        // the same playAndRecord session + engine running, remove the
        // mic tap (mic closed), loop silence in the player's own format.
        engine.inputNode.removeTap(onBus: 0); tapInstalled = false
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
            try session.setActive(true)
            if !silentPlayerAttached {
                engine.attach(silentPlayer)
                engine.connect(silentPlayer, to: engine.mainMixerNode, format: nil)
                silentPlayerAttached = true
            }
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            silentPlayer.stop()
            let format = silentPlayer.outputFormat(forBus: 0)
            let frames = AVAudioFrameCount(format.sampleRate)
            if let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) {
                buffer.frameLength = frames // one second of silence, looped
                silentPlayer.scheduleBuffer(buffer, at: nil, options: .loops)
            }
            silentPlayer.play()
            inKeepAlive = true
            if sessionAliveSince == nil { sessionAliveSince = Date() }
            lastEvent = "Keep-alive entered \(Self.timeString())"
            renewDeadline()
            startHeartbeat()
            channel.start()
            setState(.armed)
        } catch {
            inKeepAlive = false
            lastDisconnect = "Keep-alive failed: \(error.localizedDescription) \(Self.timeString())"
            endSession()
        }
    }

    private func switchToRecording() throws {
        silentPlayer.stop()
        inKeepAlive = false
        try startEngineIfNeeded() // engine already running: reinstalls tap
    }

    private func renewDeadline() {
        sessionDeadline = Date().addingTimeInterval(sessionTimeout)
    }

    // MARK: - Recording

    func beginRecording() {
        guard state != .recording && state != .transcribing else { return }
        closeTimer?.invalidate()
        closeTimer = nil
        if inKeepAlive {
            // Background switch silent keep-alive -> recording, commanded
            // from the keyboard: no app transition.
            do { try switchToRecording() } catch {
                fail("تعذّر فتح الميكروفون بالخلفية: \(error.localizedDescription)")
                return
            }
        }
        guard engine.isRunning else {
            // Not armed (e.g. stale Darwin command): arm, don't record here.
            armSession(returnToWhatsApp: false)
            return
        }
        queue.async {
            self.samples = []
            self.streamedCount = 0
            try? self.asr.beginStream()
        }
        partialText = ""
        SharedStore.partialText = ""
        renewDeadline()
        setState(.recording)
        // DispatchSourceTimer on the audio queue: a main-runloop Timer
        // does not fire reliably once this app is backgrounded behind
        // WhatsApp, which froze the live preview on-device.
        partialTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.pushPartialLocked() }
        timer.resume()
        partialTimer = timer
    }

    /// Runs on `queue`. Feeds new samples to the streaming ASR and
    /// broadcasts the partial immediately. tinyasr's stream may emit
    /// nothing until a VAD segment closes, so if the stream partial is
    /// still empty after ~2s of speech, fall back to transcribing the
    /// accumulated audio snapshot (throttled) to get live words.
    private func pushPartialLocked() {
        guard isRecordingNow, samples.count > streamedCount else { return }
        let chunk = Array(samples[streamedCount...])
        streamedCount = samples.count
        var partial = asr.pushStream(chunk)
        if partial.isEmpty, samples.count >= 32000, samples.count <= 720000,
           Date().timeIntervalSince(lastSnapshotPartialAt) >= 1.6 {
            lastSnapshotPartialAt = Date()
            if let snapshot = try? asr.transcribe(pcm: samples), !snapshot.isEmpty {
                partial = snapshot
            }
        }
        SharedStore.partialText = partial
        DarwinNotify.post(DarwinNotify.stateChanged)
        let rms = chunk.isEmpty ? 0 : sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(chunk.count))
        channel.broadcast(ChannelMessage(type: "partial",
                                          state: SharedStore.State.recording.rawValue,
                                          text: partial,
                                          level: Double(min(1, rms * 6))))
        DispatchQueue.main.async { [weak self] in self?.partialText = partial }
    }

    func stopAndTranscribe() {
        guard state == .recording else { return }
        partialTimer?.cancel()
        partialTimer = nil
        setState(.transcribing)
        queue.async { [weak self] in
            guard let self = self else { return }
            let rest = self.samples.count > self.streamedCount
                ? Array(self.samples[self.streamedCount...]) : []
            let fullRecording = self.samples
            self.samples = []
            self.streamedCount = 0
            do {
                if !rest.isEmpty { _ = self.asr.pushStream(rest) }
                let streamed = self.asr.finishStream()
                // Final text = full-context second pass over the whole
                // recording (beam=4, normalized, silence-padded), not
                // the incremental stream result. This is the accuracy
                // pass Telegram's design intends for finished audio.
                let secondPass = (try? self.asr.transcribe(pcm: fullRecording)) ?? ""
                let text = secondPass.isEmpty ? streamed : secondPass
                DispatchQueue.main.async {
                    self.lastResult = text
                    self.partialText = ""
                    SharedStore.partialText = ""
                    let id = UUID().uuidString
                    self.pendingResult = (text, id)
                    SharedStore.resultText = text
                    SharedStore.resultID = id
                    self.renewDeadline()
                    self.setState(.done)
                    self.channel.broadcast(ChannelMessage(type: "result",
                                                          state: SharedStore.State.done.rawValue,
                                                          text: text,
                                                          id: id))
                    if self.closeAfterDictation {
                        // Keyboard ack closes the session promptly; this is
                        // only a safety net if the ack never arrives.
                        self.closeTimer?.invalidate()
                        self.closeTimer = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in
                            guard let self = self, self.state != .recording else { return }
                            if self.keepAliveEnabled { self.enterKeepAlive() } else { self.endSession() }
                        }
                    } else {
                        // Long-session mode: stay armed for the next dictation.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                            if self.state == .done { self.setState(.armed) }
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async { self.fail(error.localizedDescription) }
            }
        }
    }

    /// Cancel (Telegram-style): discard the recording, insert nothing,
    /// close the mic, stay in keep-alive for the next dictation.
    func cancelRecording() {
        guard state == .recording else { return }
        partialTimer?.cancel()
        partialTimer = nil
        queue.async { [weak self] in
            guard let self = self else { return }
            _ = self.asr.finishStream()
            self.samples = []
            self.streamedCount = 0
            DispatchQueue.main.async {
                self.partialText = ""
                SharedStore.partialText = ""
                if self.keepAliveEnabled { self.enterKeepAlive() } else { self.endSession() }
            }
        }
    }

    // MARK: - Engine

    private func startEngineIfNeeded() throws {
        if engine.isRunning && tapInstalled { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetooth])
        try session.setPreferredSampleRate(16000)
        try session.setActive(true)

        let input = engine.inputNode
        // CRITICAL (v0.2.4): tap in the input node's NATIVE format.
        // v0.2.2/0.2.3 installed the tap directly in 16kHz mono; when
        // that differs from the hardware format AVAudioEngine raises an
        // uncaught NSException and the app simply closes on mic tap
        // (Rabee on-device: app opens, closes, no return, no recording).
        // Convert each buffer to 16kHz mono float with one persistent
        // converter instead.
        let nativeFormat = input.outputFormat(forBus: 0)
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                               sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: nativeFormat, to: targetFormat)
        else {
            throw NSError(domain: "Audio", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "صيغة صوت غير مدعومة"])
        }
        audioConverter = converter
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: nativeFormat) { [weak self] buffer, _ in
            guard let self = self, self.isRecordingNow,
                  let converter = self.audioConverter else { return }
            let ratio = 16000.0 / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
            guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
            var fed = false
            var convError: NSError?
            converter.convert(to: out, error: &convError) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return buffer
            }
            guard convError == nil, out.frameLength > 0,
                  let channel = out.floatChannelData?[0] else { return }
            let frames = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
            self.queue.async {
                if Double(self.samples.count) / 16000.0 < self.maxRecordingSeconds {
                    self.samples.append(contentsOf: frames)
                }
            }
        }
        tapInstalled = true
        if sessionAliveSince == nil { sessionAliveSince = Date() }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    private func startHeartbeat() {
        heartbeatTimer?.cancel()
        SharedStore.heartbeat = Date()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                if let deadline = self.sessionDeadline, Date() > deadline, self.state != .recording {
                    self.endSession()
                    return
                }
                SharedStore.heartbeat = Date()
                // Snapshot (state + latest partial + pending result) so a
                // reconnecting keyboard catches up without waiting.
                self.sendSnapshot()
            }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func setState(_ newState: SharedStore.State) {
        state = newState
        flagLock.lock()
        recordingFlag = (newState == .recording)
        flagLock.unlock()
        SharedStore.state = newState
        DarwinNotify.post(DarwinNotify.stateChanged)
        channel.broadcast(ChannelMessage(
            type: "state",
            state: newState.rawValue,
            text: newState == .recording ? partialText : nil))
    }

    private func fail(_ message: String) {
        errorMessage = message
        SharedStore.errorMessage = message
        channel.broadcast(ChannelMessage(type: "error", text: message))
        setState(.error)
    }
}
