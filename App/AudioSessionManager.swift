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
    /// Crash-loop guard: if the app died on launch repeatedly without
    /// ever reaching a stable UI, safe mode skips auto-activation and
    /// all LLM work so HAMS always opens. Manual Activate still works.
    @Published var safeMode = false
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

    /// Recording engine ONLY. Its input node is touched only while
    /// priming (foreground, briefly) or dictating. Between dictations
    /// this engine is STOPPED and reset, so iOS shows NO orange mic
    /// dot (Rabee: mic opens/closes with each dictation).
    private let engine = AVAudioEngine()
    /// Keep-alive engine: playback-only, its input node is NEVER
    /// touched, so it can run all day without holding the microphone.
    private let keepAliveEngine = AVAudioEngine()
    private let silentPlayer = AVAudioPlayerNode()
    private var silentPlayerAttached = false
    private var silentBufferScheduled = false
    private var inKeepAlive = false
    /// True only after setCategory+setActive succeeded (in foreground
    /// during Activate). Background code must NEVER reconfigure or
    /// re-activate the session: iOS throws OSStatus 560557684 ('!int',
    /// cannot interrupt others) when a backgrounded app tries to seize
    /// the session from the host chat app (Rabee 0.3.8 screenshot).
    private var sessionActive = false
    /// Mic tap was installed and verified while HAMS was foreground,
    /// so the background switch only reinstalls the tap.
    private var micPrimed = false
    private var dictationCount = 0
    private var keepAliveRearmCount = 0
    private var socketConnectCount = 0
    /// True only while the mic is actually capturing (dictation).
    /// Diagnostics must show micOpen=false in keep-alive.
    private var micOpen: Bool { tapInstalled && engine.isRunning }
    private let asr = TinyASR()
    private var audioConverter: AVAudioConverter?
    @Published var lastReturnAttempt: String = ""
    @Published var sessionAliveSince: Date?
    @Published var lastEvent: String = "—"
    @Published var lastDisconnect: String = "—"
    /// Persistent event log (survives suspension/kill) so one screenshot
    /// pinpoints why keep-alive/socket failed on-device.
    @Published var diagLog: [String] = UserDefaults.standard.stringArray(forKey: "vk.diagLog") ?? []
    @Published var originInfo: String = "unknown (no activation yet)"
    @Published var keyboardInfo: String = "no keyboard connected yet"
    @Published var listenerInfo: String = "listener not started"
    /// Confident origin app from sourceApplication, if iOS provided it.
    private var confidentOrigin: String?
    private var wasArmedBeforeInterruption = false
    private var lastActivationAt = Date.distantPast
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
        // Crash-loop guard, time-boxed: only launches that die within
        // 2 minutes of each other without reaching stable UI count.
        // Normal quick opens (keyboard flash, checking version) must
        // never accumulate into safe mode (0.3.5: safe mode then
        // blocked auto-activation, so every mic tap exited the chat).
        let now = Date().timeIntervalSince1970
        let lastLaunch = UserDefaults.standard.double(forKey: "vk.lastLaunchAt")
        var streak = UserDefaults.standard.integer(forKey: "vk.launchStreak")
        streak = (now - lastLaunch < 120) ? streak + 1 : 1
        UserDefaults.standard.set(streak, forKey: "vk.launchStreak")
        UserDefaults.standard.set(now, forKey: "vk.lastLaunchAt")
        safeMode = streak >= 3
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
                self?.socketConnectCount += 1
                self?.logDiag("keyboard socket connected #\(self?.socketConnectCount ?? 0) dictations=\(self?.dictationCount ?? 0) state=\(self?.state.rawValue ?? "?") micOpen=\(self?.micOpen ?? false)")
                self?.renewDeadline()
                self?.sendSnapshot()
            }
        }
        channel.onClientDisconnected = { [weak self] reason in
            DispatchQueue.main.async {
                self?.lastDisconnect = "\(reason) \(Self.timeString())"
                self?.logDiag("disconnect: \(reason)")
            }
        }
        channel.onListenerState = { [weak self] info in
            DispatchQueue.main.async {
                self?.listenerInfo = "\(info) \(Self.timeString())"
                self?.logDiag(info)
            }
        }
        registerAudioObservers()
        logDiag("app launched v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") bundle=\(Bundle.main.bundleIdentifier ?? "?")")
    }

    static func timeString() -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }

    func logDiag(_ event: String) {
        let line = "\(Self.timeString()) \(event)"
        diagLog.append(line)
        if diagLog.count > 40 { diagLog.removeFirst(diagLog.count - 40) }
        UserDefaults.standard.set(diagLog, forKey: "vk.diagLog")
    }

    private func handle(_ message: ChannelMessage) {
        switch message.type {
        case "hello":
            keyboardInfo = "keyboard v\(message.version ?? "?") bundle=\(message.bundleID ?? "?")"
            logDiag("hello from \(keyboardInfo)")
            sendSnapshot()
        case "diag":
            logDiag("keyboard: \(message.text ?? "")")
        case "enhanceRequest":
            // Smart Enhance runs here (main app holds the LLM; the
            // keyboard extension cannot). Text arrives and returns over
            // the loopback socket only — never leaves the device.
            let original = message.text ?? ""
            let requestID = message.id
            let started = Date()
            LLMEnhancer.shared.enhance(original,
                                       removeFillers: SharedStore.enhanceRemoveFillers) { [weak self] enhanced, mode in
                guard let self = self else { return }
                self.logDiag("enhance mode=\(mode.rawValue) chars=\(original.count)->\(enhanced.count) \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
                self.channel.broadcast(ChannelMessage(
                    type: "enhanceResult", text: enhanced, id: requestID,
                    enhanceMode: mode.rawValue))
            }
        case "command":
            switch message.command {
            case "start": lastEvent = "Start command via socket \(Self.timeString())"; beginRecording()
            case "stop": stopAndTranscribe()
            case "cancel": cancelRecording()
            case "ping": renewDeadline(); sendSnapshot()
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
            removeFillers: SharedStore.enhanceRemoveFillers,
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
            bundleID: Bundle.main.bundleIdentifier))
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
    /// Called when HAMS is opened manually: arm keep-alive with no
    /// extra tap, so switching to any chat and dictating needs no exit.
    private var autoActivateWork: DispatchWorkItem?
    func autoActivateIfNeeded() {
        // Delayed + guarded: the UI must always open first. Nothing
        // audio/LLM-related runs during launch (0.3.4 crash-on-open).
        guard !safeMode else { logDiag("safe mode: auto-activate skipped"); return }
        autoActivateWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.safeMode else { return }
            self.refreshMicPermission()
            guard self.keepAliveEnabled,
                  self.state == .idle || self.state == .error else { return }
            if !self.micAuthorized {
                // First manual open: ask once, then activate.
                self.requestMicPermission { granted in
                    if granted { self.armSession(returnToWhatsApp: false) }
                }
                return
            }
            self.logDiag("auto-activate (delayed)")
            self.armSession(returnToWhatsApp: false)
        }
        autoActivateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    /// Called by ContentView once the UI has been up a few seconds:
    /// this launch counts as stable, resetting the crash-loop streak.
    func markLaunchStable() {
        UserDefaults.standard.set(0, forKey: "vk.launchStreak")
        if safeMode {
            // This launch proved stable: exit safe mode automatically
            // and activate, instead of stranding the user with a dead
            // session until they find the button.
            safeMode = false
            logDiag("launch stable; safe mode auto-exited")
            autoActivateIfNeeded()
        }
    }

    func exitSafeMode() {
        safeMode = false
        UserDefaults.standard.set(0, forKey: "vk.launchStreak")
        logDiag("safe mode exited manually")
        autoActivateIfNeeded()
    }

    /// Activation from the keyboard (mic tap with no live session).
    /// `sourceApplication` is whatever iOS reports for the URL open
    /// (often nil for third-party apps since iOS 13 — logged either
    /// way). `signals` are keyboard-reported traits, logged for
    /// calibration; they are NOT used to guess the origin app.
    func handleKeyboardActivation(recordImmediately: Bool,
                                  sourceApplication: String?,
                                  signals: String?) {
        // AppDelegate + SwiftUI onOpenURL can both fire for one tap.
        guard Date().timeIntervalSince(lastActivationAt) > 2 else { return }
        lastActivationAt = Date()
        let known: [String: String] = [
            "net.whatsapp.WhatsApp": "whatsapp",
            "net.whatsapp.WhatsAppSMB": "business",
            "ph.telegra.Telegraph": "telegram",
        ]
        confidentOrigin = sourceApplication.flatMap { known[$0] }
        originInfo = "sourceApplication=\(sourceApplication ?? "nil")"
            + " confidentOrigin=\(confidentOrigin ?? "none")"
            + " signals: \(signals ?? "none")"
        logDiag("keyboard activation record=\(recordImmediately) \(originInfo)")
        armSession(returnToWhatsApp: confidentOrigin != nil,
                   recordImmediately: recordImmediately)
        if confidentOrigin == nil {
            lastReturnAttempt = recordImmediately
                ? "Recording — return to your chat (origin unknown, not guessing)"
                : "Ready — return to your chat (origin unknown, not guessing)"
        }
    }

    func armSession(returnToWhatsApp: Bool, recordImmediately: Bool = false) {
        requestMicPermission { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.fail("Microphone permission needed — allow it in Settings")
                return
            }
            do {
                self.renewDeadline()
                self.startHeartbeat()
                self.channel.start()
                // Prime the microphone NOW, while HAMS is foreground:
                // configure+activate the session and install/verify the
                // input tap here. Opening the mic for the first time
                // from the background is what failed on-device
                // (OSStatus 560557684 '!int').
                try self.primeMicrophoneInForeground()
                if recordImmediately {
                    self.beginRecording()
                } else if self.state != .recording && self.state != .transcribing {
                    // Keep-alive directly: engine + silent player, no
                    // mic tap first (installing then removing the tap
                    // while reconfiguring the session stopped the
                    // engine — diag: keep-alive entered with
                    // engineRunning=false, playerPlaying=false).
                    if self.keepAliveEnabled { self.enterKeepAlive() }
                    else { self.setState(.armed) }
                }
                if returnToWhatsApp {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        self?.openReturnApp()
                    }
                }
            } catch {
                self.fail("Could not start audio session: \(error.localizedDescription)")
            }
        }
    }

    /// Open the chosen WhatsApp, trying candidate URLs in order.
    /// Opening the app lands on its last open conversation; iOS offers
    /// no generic "return to previous app/conversation" API.
    /// Return ONLY to a confidently identified origin app
    /// (sourceApplication). Unknown origin: stay in HAMS — a wrong-app
    /// return (Telegram dictation landing in WhatsApp) is the fault
    /// being eliminated, so we never guess.
    func openReturnApp(manualTarget: String? = nil) {
        let target = manualTarget ?? confidentOrigin
        guard let target = target else {
            lastReturnAttempt = "Recording — return to your chat (origin unknown, not guessing)"
            logDiag("return skipped: origin unknown")
            return
        }
        let candidates: [String]
        switch target {
        case "telegram": candidates = ["tg://"]
        case "business": candidates = ["whatsapp-business://app", "whatsapp-business://"]
        default: candidates = ["whatsapp-consumer://app", "whatsapp-consumer://",
                               "https://api.whatsapp.com/", "whatsapp://app"]
        }
        func tryNext(_ index: Int) {
            guard index < candidates.count, let url = URL(string: candidates[index]) else {
                DispatchQueue.main.async { [weak self] in
                    self?.lastReturnAttempt = "Automatic return failed — recording is running, switch back to your chat manually"
                    self?.errorMessage = self?.lastReturnAttempt
                    self?.logDiag("return to \(target) failed all candidates")
                }
                return
            }
            if url.scheme != "https", !UIApplication.shared.canOpenURL(url) {
                tryNext(index + 1); return
            }
            let options: [UIApplication.OpenExternalURLOptionsKey: Any] =
                url.scheme == "https" ? [.universalLinksOnly: true] : [:]
            UIApplication.shared.open(url, options: options) { [weak self] success in
                DispatchQueue.main.async {
                    self?.lastReturnAttempt = success
                        ? "Returned to \(target) via \(candidates[index])"
                        : "Failed \(candidates[index]), trying next"
                    self?.logDiag("return to \(target) via \(candidates[index]) success=\(success)")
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
        silentBufferScheduled = false
        sessionActive = false
        micPrimed = false
        silentPlayer.stop()
        engine.inputNode.removeTap(onBus: 0); tapInstalled = false
        engine.stop(); engine.reset()
        keepAliveEngine.stop(); keepAliveEngine.reset()
        silentPlayerAttached = false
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
    private func enterKeepAlive(setArmedState: Bool = true) {
        closeTimer?.invalidate(); closeTimer = nil
        keepAliveRearmCount += 1
        // Already healthy: just renew, do not churn engines/player
        // (repeated churn after every dictation/ack killed sessions).
        if inKeepAlive, keepAliveEngine.isRunning, silentPlayer.isPlaying, !micOpen {
            renewDeadline(); channel.start(); startHeartbeat()
            if setArmedState, state != .armed { setState(.armed) }
            logDiag("keep-alive renewed #\(keepAliveRearmCount) dictations=\(dictationCount) micOpen=\(micOpen)")
            return
        }
        if setArmedState { partialTimer?.cancel(); partialTimer = nil }
        // Close the mic FIRST and completely: remove tap, stop and
        // reset the recording engine. Merely removing the tap while
        // that engine kept running left its input node live and the
        // orange dot on all day (0.3.9/0.4.0 on-device).
        engine.inputNode.removeTap(onBus: 0); tapInstalled = false
        if engine.isRunning { engine.stop() }
        engine.reset()
        do {
            // Fast path (normal case, incl. from background after a
            // dictation): session already configured+activated in the
            // foreground and engine already running. Do NOT stop the
            // engine, reconfigure the category, or call setActive
            // again — doing so from the background throws '!int'
            // (560557684) and kills the session.
            if !sessionActive {
                silentPlayer.stop(); silentBufferScheduled = false
                try configureAudioSession()
            }
            if !silentPlayerAttached {
                keepAliveEngine.attach(silentPlayer)
                keepAliveEngine.connect(silentPlayer, to: keepAliveEngine.mainMixerNode, format: nil)
                silentPlayerAttached = true
            }
            if !silentBufferScheduled {
                let format = silentPlayer.outputFormat(forBus: 0)
                let frames = AVAudioFrameCount(format.sampleRate)
                if let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) {
                    buffer.frameLength = frames
                    // Ultra-low-amplitude 30Hz tone (inaudible) instead of
                    // pure digital silence: iOS can suspend background
                    // audio apps whose output is all zeros.
                    if let channels = buffer.floatChannelData {
                        for ch in 0..<Int(format.channelCount) {
                            for i in 0..<Int(frames) {
                                channels[ch][i] = Float(0.0008 * sin(2 * Double.pi * 30 * Double(i) / format.sampleRate))
                            }
                        }
                    }
                    silentPlayer.scheduleBuffer(buffer, at: nil, options: .loops)
                    silentBufferScheduled = true
                }
            }
            silentPlayer.volume = 1.0
            if !keepAliveEngine.isRunning {
                keepAliveEngine.prepare()
                try keepAliveEngine.start()
            }
            if !silentPlayer.isPlaying { silentPlayer.play() }
            guard keepAliveEngine.isRunning, !micOpen else {
                throw NSError(domain: "Audio", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Engine did not start for keep-alive"])
            }
            inKeepAlive = true
            if sessionAliveSince == nil { sessionAliveSince = Date() }
            lastEvent = "Keep-alive entered \(Self.timeString())"
            logDiag("keep-alive entered keepAliveEngineRunning=\(keepAliveEngine.isRunning) playerPlaying=\(silentPlayer.isPlaying) sessionActive=\(sessionActive) micPrimed=\(micPrimed) micOpen=\(micOpen)")
            renewDeadline()
            startHeartbeat()
            channel.start()
            if setArmedState { setState(.armed) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self, self.inKeepAlive else { return }
                if !self.silentPlayer.isPlaying && self.keepAliveEngine.isRunning {
                    self.silentPlayer.play()
                }
                if !self.keepAliveEngine.isRunning || !self.silentPlayer.isPlaying || self.micOpen {
                    if self.state == .armed || self.state == .done {
                        self.logDiag("keep-alive verify failed keepAliveEngineRunning=\(self.keepAliveEngine.isRunning) playerPlaying=\(self.silentPlayer.isPlaying) micOpen=\(self.micOpen) — retrying")
                        self.enterKeepAlive(setArmedState: self.state == .armed)
                    }
                } else {
                    self.logDiag("keep-alive verified alive sessionActive=\(self.sessionActive) micPrimed=\(self.micPrimed) micOpen=\(self.micOpen)")
                }
            }
        } catch {
            inKeepAlive = false
            lastDisconnect = "Keep-alive deferred/failed: \(Self.describe(error)) \(Self.timeString())"
            logDiag("keep-alive FAILED: \(Self.describe(error)) micOpen=\(micOpen)")
            // No error state / no exit: foreground observer re-arms.
            // Only surface if HAMS itself is foreground.
            if UIApplication.shared.applicationState == .active {
                fail("Could not stay ready in background: \(Self.describe(error))")
            } else if setArmedState {
                setState(.armed)
            }
        }
    }

    private func switchToRecording() throws {
        silentPlayer.stop()
        silentBufferScheduled = false
        inKeepAlive = false
        // Stop the keep-alive engine before starting the recording
        // engine: two AVAudioEngines running on one playAndRecord
        // session made engine.start throw 2003329396 ('what').
        // enterKeepAlive() restarts it after the dictation.
        if keepAliveEngine.isRunning { keepAliveEngine.stop() }
        // Tap only. Session was configured+activated and the mic
        // primed in the foreground during Activate; reconfiguring
        // category/sample-rate or calling setActive here (background)
        // is exactly what threw OSStatus 560557684 ('!int').
        try startRecordingEngine()
        logDiag("background mic switch ok engineRunning=\(engine.isRunning) sessionActive=\(sessionActive) micPrimed=\(micPrimed) micOpen=\(micOpen)")
    }

    /// Install tap + start recording engine, with one full reset
    /// retry. A tap format read from a stopped/reset engine can be
    /// stale (wrong sample rate), which throws 'what' on start;
    /// the retry re-reads the live native format.
    private func startRecordingEngine() throws {
        if engine.isRunning && tapInstalled { return }
        do {
            try installMicTap()
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
        } catch {
            logDiag("recording engine start failed \(Self.describe(error)) — reset + retry")
            engine.inputNode.removeTap(onBus: 0); tapInstalled = false
            if engine.isRunning { engine.stop() }
            engine.reset()
            audioConverter = nil
            try installMicTap()
            engine.prepare()
            try engine.start()
        }
    }

    static func describe(_ error: Error) -> String {
        let e = error as NSError
        return "\(e.localizedDescription) [\(e.domain) \(e.code)]"
    }

    /// The ONE session configuration, applied in the foreground.
    /// Same category/options for keep-alive and recording, so the
    /// background switch never needs to reconfigure anything.
    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        // Foreground ONLY. Calling setCategory/setActive from the
        // background throws 560557684 ('!int') — Rabee 0.4.0 screenshot
        // "Could not stay ready in background". mixWithOthers/duckOthers
        // so we never seize audio from the host chat app.
        guard UIApplication.shared.applicationState == .active else {
            logDiag("session activation DEFERRED (background, never setActive here)")
            throw NSError(domain: "Audio", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "Session activation deferred until HAMS is foreground"])
        }
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP,
                                          .mixWithOthers, .duckOthers])
        // Do NOT force 16kHz: hardware runs 48kHz and a mismatched
        // preferred rate makes engine.start throw 2003329396 ('what')
        // on-device (0.4.3). Tap converts 48kHz -> 16kHz instead.
        try? session.setPreferredSampleRate(48000)
        try session.setActive(true)
        sessionActive = true
        let inputs = session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
        logDiag("session configured+active category=\(session.category.rawValue) mode=\(session.mode.rawValue) sampleRate=\(session.sampleRate) inputs=\(inputs) appState=\(UIApplication.shared.applicationState.rawValue)")
    }

    /// Foreground-only: configure session, install mic tap, start
    /// engine, verify a real input format. Leaves engine running so
    /// keep-alive inherits a live session; enterKeepAlive then only
    /// removes the tap and starts the silent player.
    private func primeMicrophoneInForeground() throws {
        if !sessionActive { try configureAudioSession() }
        // Attach the keep-alive player BEFORE first engine start:
        // attaching/connecting nodes to a running engine in the
        // background is another avoidable reconfiguration.
        if !silentPlayerAttached {
            keepAliveEngine.attach(silentPlayer)
            keepAliveEngine.connect(silentPlayer, to: keepAliveEngine.mainMixerNode, format: nil)
            silentPlayerAttached = true
        }
        try startRecordingEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, engine.isRunning else {
            throw NSError(domain: "Audio", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Microphone input not available (format \(format))"])
        }
        micPrimed = true
        if sessionAliveSince == nil { sessionAliveSince = Date() }
        logDiag("mic primed foreground format=\(format.sampleRate)Hz/\(format.channelCount)ch engineRunning=\(engine.isRunning)")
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
                fail("Could not open microphone in background: \(Self.describe(error))")
                logDiag("background mic switch FAILED: \(Self.describe(error)) sessionActive=\(sessionActive) micPrimed=\(micPrimed) engineRunning=\(engine.isRunning)")
                return
            }
        }
        guard engine.isRunning || sessionActive else {
            // Socket command arrived but session dead (keep-alive was
            // killed): re-arm AND record, still without leaving the
            // host app — the socket command itself proves we can.
            logDiag("start command but engine not running — re-arming + recording in place")
            armSession(returnToWhatsApp: false, recordImmediately: true)
            return
        }
        if !micOpen {
            do { try switchToRecording() } catch {
                fail("Could not open microphone: \(Self.describe(error))")
                return
            }
        }
        logDiag("recording started in place (no app switch) micOpen=\(micOpen)")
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
        // Mic closes NOW, before transcription/ack: orange dot off
        // as soon as dictation ends, not after insert/ack timeout.
        if keepAliveEnabled { enterKeepAlive(setArmedState: false) }
        else {
            engine.inputNode.removeTap(onBus: 0); tapInstalled = false
            if engine.isRunning { engine.stop() }
            engine.reset()
            logDiag("mic closed after dictation micOpen=\(micOpen)")
        }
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
                    self.dictationCount += 1
                    self.logDiag("dictation #\(self.dictationCount) done, re-arming keep-alive")
                    if self.keepAliveEnabled {
                        // Re-arm NOW (mic already closed, playback-only):
                        // waiting for ack/25s timer left state=.done and
                        // sessions died after a few dictations.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            if self.state == .done { self.enterKeepAlive() }
                        }
                    } else if self.closeAfterDictation {
                        self.closeTimer?.invalidate()
                        self.closeTimer = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in
                            guard let self = self, self.state != .recording else { return }
                            self.endSession()
                        }
                    } else if self.keepAliveEnabled {
                        // Stay ready with mic tap removed (no orange dot).
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                            if self.state == .done { self.enterKeepAlive() }
                        }
                    } else {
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
        if keepAliveEnabled { enterKeepAlive(setArmedState: false) }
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
        // Foreground/recovery path only. Background recording goes
        // through switchToRecording() (tap only, no reconfigure).
        try primeMicrophoneInForeground()
    }

    /// Install the input tap in the native hardware format (see
    /// v0.2.4 crash note) converting to 16kHz mono. Safe to call in
    /// the background when the session is already active and the
    /// engine already running — it touches neither category nor
    /// setActive.
    private func installMicTap() throws {
        if tapInstalled { return }
        let input = engine.inputNode
        let nativeFormat = input.outputFormat(forBus: 0)
        logDiag("installMicTap nativeFormat=\(nativeFormat.sampleRate)Hz/\(nativeFormat.channelCount)ch engineRunning=\(engine.isRunning) sessionRate=\(AVAudioSession.sharedInstance().sampleRate)")
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                               sampleRate: 16000, channels: 1, interleaved: false)
        else {
            throw NSError(domain: "Audio", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Unsupported audio format \(nativeFormat)"])
        }
        audioConverter = nil
        input.removeTap(onBus: 0)
        // format: nil = tap in the node's native hardware format.
        // Passing an explicit format read while the engine was
        // stopped/reset can mismatch the live hardware format and
        // engine.start throws 2003329396 ('what') (0.4.3 on-device).
        // The converter is built lazily from the first real buffer.
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            guard let self = self, self.isRecordingNow else { return }
            if self.audioConverter == nil
                || self.audioConverter?.inputFormat.sampleRate != buffer.format.sampleRate
                || self.audioConverter?.inputFormat.channelCount != buffer.format.channelCount {
                self.audioConverter = AVAudioConverter(from: buffer.format, to: targetFormat)
            }
            guard let converter = self.audioConverter else { return }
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
    }

    private func startHeartbeat() {
        heartbeatTimer?.cancel()
        SharedStore.heartbeat = Date()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                if let deadline = self.sessionDeadline, Date() > deadline,
                   self.state != .recording, !self.keepAliveEnabled {
                    self.endSession()
                    return
                }
                if self.keepAliveEnabled, self.state == .armed || self.state == .done,
                   (!self.keepAliveEngine.isRunning || !self.silentPlayer.isPlaying || self.micOpen) {
                    // Self-heal: keep-alive engine/player died, or mic
                    // somehow still open between dictations.
                    self.logDiag("keep-alive self-heal keepAliveEngineRunning=\(self.keepAliveEngine.isRunning) playerPlaying=\(self.silentPlayer.isPlaying) micOpen=\(self.micOpen)")
                    self.enterKeepAlive()
                }
                if self.keepAliveEnabled { self.channel.start(); self.renewDeadline() }
                SharedStore.heartbeat = Date()
                // Snapshot (state + latest partial + pending result) so a
                // reconnecting keyboard catches up without waiting.
                self.sendSnapshot()
            }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func registerAudioObservers() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification,
                       object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
            guard let self = self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            self.logDiag("audio interruption \(type == .began ? "began" : "ended") state=\(self.state.rawValue)")
            if type == .began {
                self.sessionActive = false
                self.wasArmedBeforeInterruption = (self.state == .armed || self.state == .recording)
            } else if self.wasArmedBeforeInterruption, self.keepAliveEnabled,
                      self.state != .recording {
                self.wasArmedBeforeInterruption = false
                // Interruption ended: session must be re-activated
                // before keep-alive; enterKeepAlive reconfigures only
                // because sessionActive is now false.
                self.enterKeepAlive()
            }
        }
        nc.addObserver(forName: AVAudioSession.routeChangeNotification,
                       object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
            guard let self = self else { return }
            self.logDiag("audio route change state=\(self.state.rawValue) engineRunning=\(self.engine.isRunning)")
            if self.keepAliveEnabled, self.state == .armed, !self.keepAliveEngine.isRunning {
                self.enterKeepAlive()
            }
        }
        nc.addObserver(forName: .AVAudioEngineConfigurationChange,
                       object: engine, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.logDiag("engine configuration change state=\(self.state.rawValue) engineRunning=\(self.engine.isRunning)")
            if self.keepAliveEnabled, self.state == .armed {
                self.enterKeepAlive()
            }
        }
        nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                       object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.logDiag("media services reset state=\(self.state.rawValue)")
            if self.keepAliveEnabled, self.state != .recording {
                self.silentPlayerAttached = false
                self.silentBufferScheduled = false
                self.sessionActive = false
                self.tapInstalled = false
                self.enterKeepAlive()
            }
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                       object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.logDiag("app backgrounded state=\(self.state.rawValue) keepAliveEngineRunning=\(self.keepAliveEngine.isRunning) playerPlaying=\(self.silentPlayer.isPlaying) micOpen=\(self.micOpen)")
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification,
                       object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.logDiag("app foregrounded state=\(self.state.rawValue) micOpen=\(self.micOpen) sessionActive=\(self.sessionActive) aliveSince=\(self.sessionAliveSince?.description ?? "nil")")
            if self.keepAliveEnabled, self.state != .recording, !self.sessionActive {
                self.logDiag("foreground recovery: re-arming session")
                self.armSession(returnToWhatsApp: false)
            }
        }
        nc.addObserver(forName: UIApplication.willTerminateNotification,
                       object: nil, queue: .main) { [weak self] _ in
            self?.logDiag("app terminating")
        }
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
