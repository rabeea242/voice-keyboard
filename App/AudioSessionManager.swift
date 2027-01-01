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
    /// Web Capture toggle lives in app Settings (Controls), not on
    /// the keyboard (Rabee: flask ruined the look). Synced to the
    /// keyboard in every snapshot over the socket.
    @Published var webCaptureEnabled: Bool {
        didSet {
            UserDefaults.standard.set(webCaptureEnabled, forKey: "vk.webCaptureEnabled")
            if webCaptureEnabled { startWebKeepAwake(); scheduleWebArmExpiry() }
            sendSnapshot()
        }
    }
    /// Apple key-click sound toggle (Controls). Default ON.
    /// Synced to the keyboard in every snapshot over the socket;
    /// the extension caches it (App Group does not cross under
    /// free re-signing). iOS gives keyboards no way to read the
    /// system Keyboard Clicks toggle, hence this in-app switch.
    @Published var keyClickSoundEnabled: Bool {
        didSet {
            SharedStore.keyClickSound = keyClickSoundEnabled
            sendSnapshot()
        }
    }
    @Published var keepAliveMinutes: Int {
        didSet { UserDefaults.standard.set(keepAliveMinutes, forKey: "vk.keepAliveMinutes") }
    }

    /// Recording engine. Once primed in the foreground it is NEVER
    /// paused/stopped between dictations: resuming a paused engine
    /// from the background throws 'what' 2003329396 on-device
    /// (0.4.5: Ready, then background mic open failed). Between
    /// dictations the tap is removed and the input node disconnected;
    /// background switch is reconnect-free tap install on the already
    /// running engine (proven 0.3.9 path). Tradeoff: iOS may still
    /// show the orange dot during the 30-min session window — that
    /// is inherent to Background Audio session architecture; samples
    /// are only captured while dictating (tap gated by recordingFlag).
    private let engine = AVAudioEngine()
    /// Keep-alive playback via AVAudioPlayer (NOT a second engine):
    /// the two-engine design broke mic opening on-device (0.4.3/0.4.4
    /// 'what' 2003329396 on Activate; single engine worked in 0.3.9).
    /// Player loops an inaudible tone; recording engine keeps running
    /// with tap removed + input disconnected between dictations.
    private var silentPlayer: AVAudioPlayer?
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
    /// EXPERIMENTAL WKWebView capture: audio arrives from the keyboard
    /// over the socket; this app never opens its own microphone.
    private var webCaptureActive = false
    private var webSessionActivated = false
    // Web Capture reliability counters (Rabee 2026-12-28: live box
    // mostly empty). Logged on stop so one Diagnostics screenshot
    // shows where partials died: chunks in, partials out/acked/retried.
    private var webArmed = false
    private var webArmExpiry: DispatchWorkItem?
    private var webChunksReceived = 0
    private var webChunkDupes = 0
    private var lastWebChunkSeq = 0
    private var partialSeq = 0
    private var partialsSent = 0
    private var partialsAcked = 0
    private var partialRetries = 0
    private var lastPartialMessage: ChannelMessage?
    private var lastPartialSentAt = Date.distantPast
    private var lastPartialAckSeq = 0
    private var webBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Chunks that arrived before webStart was processed (lost/reordered
    /// start). Previously acked then discarded, so the keyboard deleted
    /// its buffer and the speech was gone. Buffered here and drained
    /// in seq order by beginWebRecording; only acked once accepted.
    private var preStartWebChunks: [(seq: Int, floats: [Float], at: Date)] = []
    private var webChunksBufferedPreStart = 0
    private var lastNonEmptyPartial = ""
    /// When the live partial last actually CHANGED, and how many
    /// samples had streamed then. tinyasr's stream only emits when
    /// a VAD segment closes, so continuous speech (no pause) leaves
    /// the partial frozen for many seconds — the glass box stalled
    /// at ~3 lines until finish/next segment (Rabee 2027-01-02).
    /// The old snapshot fallback only fired when the partial was
    /// EMPTY, never when it was merely stale.
    private var lastPartialChangeAt = Date.distantPast
    private var samplesAtPartialChange = 0
    private let maxRecordingSeconds = 300.0
    /// Long-session mode: armed up to 4 hours, renewed on every dictation.
    /// Per-dictation mode (default): short safety deadline only, and the
    /// session closes right after the result is inserted.
    private var sessionTimeout: TimeInterval { closeAfterDictation ? TimeInterval(keepAliveMinutes * 60) : 4 * 60 * 60 }
    private var closeTimer: Timer?

    /// Result not yet acknowledged by the keyboard; resent in snapshots
    /// so a reconnecting keyboard still inserts it exactly once.
    private var pendingResult: (text: String, id: String, at: Date)?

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
        webCaptureEnabled = UserDefaults.standard.object(forKey: "vk.webCaptureEnabled") as? Bool ?? true
        keyClickSoundEnabled = SharedStore.keyClickSound
        keepAliveMinutes = 60 // idle window 60min (was 30: Rabee hit expiry after 15-30min idle, 2027-01-01), renewed by dictation, keyboard appearance, typing activity and ping while keyboard visible. Mic tap stays removed between dictations; silent playback only.
        DarwinNotify.observe(DarwinNotify.startRecording) { [weak self] in
            DispatchQueue.main.async { self?.beginRecording() }
        }
        DarwinNotify.observe(DarwinNotify.stopRecording) { [weak self] in
            DispatchQueue.main.async { self?.stopAndTranscribe() }
        }
        DarwinNotify.observe(DarwinNotify.pauseRecording) { [weak self] in
            DispatchQueue.main.async { self?.pauseRecording() }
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
        case "activity":
            // Keyboard appeared / Rabee is typing: that is use, so
            // renew the idle deadline and make sure keep-alive is
            // actually running if a session exists.
            renewDeadline()
            channel.start()
            if keepAliveEnabled, state == .armed || state == .done,
               silentPlayer?.isPlaying != true {
                enterKeepAlive()
            }
            // Paused dictation: activity only renews the deadline
            // (above); samples/partial stay retained for resume.
            sendSnapshot()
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
                                       removeFillers: SharedStore.enhanceRemoveFillers,
                                       onInstant: { [weak self] instant in
                // Deterministic result immediately; smart refine follows.
                self?.channel.broadcast(ChannelMessage(
                    type: "enhancePartial", text: instant, id: requestID,
                    enhanceMode: "rules-instant"))
            }) { [weak self] enhanced, mode in
                guard let self = self else { return }
                self.logDiag("enhance mode=\(mode.rawValue) chars=\(original.count)->\(enhanced.count) \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
                self.channel.broadcast(ChannelMessage(
                    type: "enhanceResult", text: enhanced, id: requestID,
                    enhanceMode: mode.rawValue))
            }
        case "command":
            switch message.command {
            case "start": lastEvent = "Start command via socket \(Self.timeString())"; beginRecording()
            case "webArm":
                // Pre-arm keep-awake while keyboard is merely visible
                // in Web Capture mode, BEFORE any dictation: starting
                // keep-awake only on webStart is too late if iOS has
                // already suspended us behind the chat app.
                webArmed = true
                channel.start()
                startWebKeepAwake()
                scheduleWebArmExpiry()
            case "webDisarm":
                webArmed = false
                webArmExpiry?.cancel()
                if !webCaptureActive && state != .recording { stopWebKeepAwake() }
            case "webStart": beginWebRecording()
            case "webStop": stopAndTranscribe()
            case "webCancel": cancelRecording()
            case "pause", "webPause": pauseRecording()
            case "resume", "webResume": resumeRecording()
            case "stop": stopAndTranscribe()
            case "cancel": cancelRecording()
            case "ping":
                renewDeadline()
                if webArmed { startWebKeepAwake(); scheduleWebArmExpiry() }
                sendSnapshot()
            default: break
            }
        case "partialAck":
            if let seq = message.seq, seq > lastPartialAckSeq {
                lastPartialAckSeq = seq
                partialsAcked += 1
            }
        case "webAudio":
            guard let b64 = message.text, let data = Data(base64Encoded: b64) else { return }
            let floats: [Float] = data.withUnsafeBytes { raw in
                raw.bindMemory(to: Int16.self).map { Float($0) / 32768.0 }
            }
            if let seq = message.seq, seq <= lastWebChunkSeq, webCaptureActive {
                webChunkDupes += 1
                channel.broadcast(ChannelMessage(type: "chunkAck", seq: seq))
                return
            }
            if state == .paused {
                // Stray chunk after pause (tracks already stopped in
                // the keyboard): ack so its buffer clears, discard —
                // speech while paused must never be transcribed and
                // must never auto-resume the dictation.
                if let seq = message.seq {
                    channel.broadcast(ChannelMessage(type: "chunkAck", seq: seq))
                }
                return
            }
            if webCaptureActive, state == .recording {
                if let seq = message.seq {
                    lastWebChunkSeq = seq
                    channel.broadcast(ChannelMessage(type: "chunkAck", seq: seq))
                }
                webChunksReceived += 1
                queue.async {
                    if Double(self.samples.count) / 16000.0 < self.maxRecordingSeconds {
                        self.samples.append(contentsOf: floats)
                    }
                }
            } else if state != .transcribing {
                // webStart lost/reordered: buffer, ack only because we
                // now hold the audio; drained by beginWebRecording.
                let seq = message.seq ?? (preStartWebChunks.last?.seq ?? 0) + 1
                if !preStartWebChunks.contains(where: { $0.seq == seq }) {
                    preStartWebChunks.append((seq, floats, Date()))
                    webChunksBufferedPreStart += 1
                }
                channel.broadcast(ChannelMessage(type: "chunkAck", seq: seq))
                // Audio arriving means a dictation is happening even if
                // webStart never landed: start now and drain.
                if webCaptureEnabled { beginWebRecording() }
            }
        case "ack":
            if let id = message.id, pendingResult?.id == id {
                pendingResult = nil
                stopWebKeepAwake()
                SharedStore.clearResult()
                if closeAfterDictation && state != .recording && state != .paused && state != .transcribing {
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

    /// Height changed in the app's adjust screen: push it to any
    /// connected keyboard immediately over the socket (the App Group
    /// suite does not cross under free re-signing). If no keyboard is
    /// connected, the next snapshot on connect/ping carries it and
    /// the extension caches it in its own defaults.
    func publishKeyboardHeight() {
        channel.start()
        sendSnapshot()
    }

    private func sendSnapshot() {
        channel.broadcast(ChannelMessage(
            type: "state",
            state: state.rawValue,
            text: (state == .recording || state == .paused) ? partialText : nil,
            id: nil,
            removeFillers: SharedStore.enhanceRemoveFillers,
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
            bundleID: Bundle.main.bundleIdentifier,
            webCaptureEnabled: webCaptureEnabled,
            keyboardHeightDelta: SharedStore.keyboardHeightDelta,
            keyClickSound: keyClickSoundEnabled))
        if let pending = pendingResult, Date().timeIntervalSince(pending.at) < 60 {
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
                LLMEnhancer.shared.warm() // preload model + prompt cache
                // Prime the microphone NOW, while HAMS is foreground:
                // configure+activate the session and install/verify the
                // input tap here. Opening the mic for the first time
                // from the background is what failed on-device
                // (OSStatus 560557684 '!int').
                // Web Capture mode / backgrounded auto-activate: the
                // keyboard holds the mic, this app only runs tinyasr
                // over the socket. Never fail with "deferred until
                // foreground" — that error is meaningless there.
                if self.state == .paused {
                    // Paused dictation retained: opening HAMS must
                    // not prime the mic or reset state to armed.
                    self.sendSnapshot()
                    return
                }
                guard UIApplication.shared.applicationState == .active else {
                    self.logDiag("armSession in background: socket only, mic priming deferred silently (web capture needs no session)")
                    self.errorMessage = nil
                    if self.state == .error { self.setState(.idle) }
                    return
                }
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
        sessionActive = false
        micPrimed = false
        silentPlayer?.stop(); silentPlayer = nil
        engine.inputNode.removeTap(onBus: 0); tapInstalled = false
        engine.stop(); engine.reset()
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

    /// Background self-heal bridge: playAndRecord activation is
    /// foreground-only ('!int'), but a playback session activates
    /// fine in background (proven: web keep-awake webSession=true).
    /// Silent playback keeps the process + socket alive so the live
    /// box works with NO manual End Session / re-activate. Mic
    /// priming still happens next foreground open; Web Capture
    /// needs no app mic at all.
    @discardableResult
    private func activatePlaybackBridge() -> Bool {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default,
                                                           options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            webSessionActivated = true
            logDiag("background playback bridge active (self-heal, no foreground needed)")
            return true
        } catch {
            logDiag("background playback bridge FAILED: \(Self.describe(error))")
            return false
        }
    }

    /// Mic closed, silent audio keeps the app alive in background so the
    /// keyboard can start the next dictation with no transition.
    private func enterKeepAlive(setArmedState: Bool = true) {
        closeTimer?.invalidate(); closeTimer = nil
        keepAliveRearmCount += 1
        if inKeepAlive, silentPlayer?.isPlaying == true, !micOpen {
            renewDeadline(); channel.start(); startHeartbeat()
            if setArmedState, state != .armed { setState(.armed) }
            logDiag("keep-alive renewed #\(keepAliveRearmCount) dictations=\(dictationCount) micOpen=\(micOpen)")
            return
        }
        if setArmedState { partialTimer?.cancel(); partialTimer = nil }
        // Between dictations: remove tap + disconnect input node, but
        // NEVER pause the engine — background resume of a paused
        // engine throws 'what' 2003329396 (0.4.5 on-device).
        engine.inputNode.removeTap(onBus: 0); tapInstalled = false
        engine.disconnectNodeOutput(engine.inputNode)
        if !engine.isRunning, UIApplication.shared.applicationState == .active {
            engine.prepare(); try? engine.start()
        }
        do {
            if !sessionActive {
                if UIApplication.shared.applicationState == .active {
                    try configureAudioSession()
                } else if !activatePlaybackBridge() {
                    throw NSError(domain: "Audio", code: 5,
                                  userInfo: [NSLocalizedDescriptionKey: "Background playback bridge failed"])
                }
            }
            if silentPlayer == nil {
                silentPlayer = try AVAudioPlayer(data: Self.inaudibleToneWAV())
                silentPlayer?.numberOfLoops = -1
                silentPlayer?.volume = 0.01
                silentPlayer?.prepareToPlay()
            }
            if silentPlayer?.isPlaying != true { silentPlayer?.play() }
            guard silentPlayer?.isPlaying == true, !micOpen else {
                throw NSError(domain: "Audio", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Keep-alive player did not start"])
            }
            inKeepAlive = true
            if sessionAliveSince == nil { sessionAliveSince = Date() }
            lastEvent = "Keep-alive entered \(Self.timeString())"
            logDiag("keep-alive entered engineNeverPaused=true playerPlaying=\(silentPlayer?.isPlaying ?? false) engineRunning=\(engine.isRunning) sessionActive=\(sessionActive) micPrimed=\(micPrimed) micOpen=\(micOpen)")
            renewDeadline(); startHeartbeat(); channel.start()
            if setArmedState { setState(.armed) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self, self.inKeepAlive else { return }
                if self.silentPlayer?.isPlaying != true || self.micOpen {
                    if self.state == .armed || self.state == .done {
                        self.logDiag("keep-alive verify failed playerPlaying=\(self.silentPlayer?.isPlaying ?? false) micOpen=\(self.micOpen) — retrying")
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
            if UIApplication.shared.applicationState == .active {
                fail("Could not stay ready in background: \(Self.describe(error))")
            } else if setArmedState { setState(.armed) }
        }
    }

    /// 1s 30Hz ultra-low-amplitude WAV in memory for AVAudioPlayer
    /// keep-alive (pure digital silence can get background audio
    /// suspended; this is inaudible).
    private static func inaudibleToneWAV() -> Data {
        let rate = 44100, frames = rate
        var data = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        data.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + frames * 2))
        data.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1)
        u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        data.append("data".data(using: .ascii)!); u32(UInt32(frames * 2))
        for i in 0..<frames {
            let v = Int16(0.0008 * 32767 * sin(2 * Double.pi * 30 * Double(i) / Double(rate)))
            u16(UInt16(bitPattern: v))
        }
        return data
    }

    private func switchToRecording() throws {
        silentPlayer?.pause()
        inKeepAlive = false
        // Engine never paused: background switch is tap install only
        // on the running engine. No category/setActive ('!int'), no
        // engine start/resume in background ('what').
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
        // Proven 0.3.9 options exactly. mixWithOthers/duckOthers
        // (added 0.4.3) coincided with 'what' mic-open failures.
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP])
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

    /// Plain session state for the app UI (Rabee: duration was
    /// unclear). E.g. "Session ready until 23:40 (47 min left)".
    var sessionReadyText: String {
        guard let deadline = sessionDeadline, state == .armed || state == .done else {
            return state == .paused ? "Dictation paused — tap the mic in the keyboard to resume"
                : state == .recording ? "Recording now"
                : "Session not active — tap Activate, or tap the mic in the keyboard"
        }
        let mins = max(0, Int(deadline.timeIntervalSinceNow / 60))
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return "Session ready until \(f.string(from: deadline)) (\(mins) min left, renews while you type/dictate)"
    }

    // MARK: - Recording

    /// Experimental: keyboard captured the audio itself (WKWebView);
    /// we only run tinyasr. No mic, no keep-alive, no orange dot here.
    /// Web Capture: this app holds no mic and arms no session, so iOS
    /// suspends it behind the chat app — partials/result then only
    /// arrive when Rabee opens HAMS (2026-12-28). Keep the process
    /// awake ONLY for the dictation: silent playback (background
    /// audio) + a background task, stopped on ack/timeout.
    private func startWebKeepAwake() {
        if webBackgroundTask == .invalid {
            webBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "hams-web-dictation") { [weak self] in
                self?.stopWebKeepAwake()
            }
        }
        // Silent playback only keeps us awake if the audio session is
        // actually active with a playback-capable category. In web mode
        // no session was armed, so player.play() alone could fail and
        // iOS suspended us (partials only on opening HAMS). Activate a
        // playback session for the dictation only; torn down on ack.
        if !sessionActive && !inKeepAlive {
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default,
                                                               options: [.mixWithOthers])
                try AVAudioSession.sharedInstance().setActive(true)
                webSessionActivated = true
            } catch {
                logDiag("web keep-awake session activate FAILED: \(Self.describe(error))")
            }
        }
        if silentPlayer == nil {
            silentPlayer = try? AVAudioPlayer(data: Self.inaudibleToneWAV())
            silentPlayer?.numberOfLoops = -1
            silentPlayer?.volume = 0.01
            silentPlayer?.prepareToPlay()
        }
        if silentPlayer?.isPlaying != true { silentPlayer?.play() }
        logDiag("web keep-awake playerPlaying=\(silentPlayer?.isPlaying ?? false) sessionActive=\(sessionActive) webSession=\(webSessionActivated)")
    }
    private func scheduleWebArmExpiry() {
        webArmExpiry?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.webCaptureActive, self.state != .recording else { return }
            self.webArmed = false
            self.stopWebKeepAwake()
            self.logDiag("web keep-awake expired (keyboard gone/idle)")
        }
        webArmExpiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 50, execute: work)
    }
    private func stopWebKeepAwake() {
        // Keep the silent player + playback session as the keep-alive
        // bridge: pausing/deactivating here suspended the app, killed
        // the socket, and forced manual End Session + re-activate.
        if keepAliveEnabled && !sessionActive {
            if silentPlayer?.isPlaying != true { silentPlayer?.play() }
            inKeepAlive = silentPlayer?.isPlaying == true
            if webBackgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(webBackgroundTask)
                webBackgroundTask = .invalid
            }
            logDiag("web keep-awake -> playback bridge kept playerPlaying=\(silentPlayer?.isPlaying ?? false)")
            return
        }
        if !inKeepAlive { silentPlayer?.pause() }
        if webSessionActivated && !inKeepAlive && !sessionActive {
            webSessionActivated = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        if webBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(webBackgroundTask)
            webBackgroundTask = .invalid
        }
    }

    func beginWebRecording() {
        // Duplicate webStart (keyboard watchdog resend): if already
        // web-recording, just re-snapshot so live partials resume;
        // never reset samples mid-dictation.
        if webCaptureActive && (state == .recording || state == .paused) {
            // Duplicate webStart (watchdog / stop-flush) must never
            // reset samples or un-pause a paused dictation.
            startWebKeepAwake()
            sendSnapshot()
            return
        }
        pendingResult = nil; SharedStore.clearResult()
        guard state != .recording && state != .transcribing else { sendSnapshot(); return }
        webCaptureActive = true
        webChunksReceived = 0; webChunkDupes = 0; lastWebChunkSeq = 0
        lastNonEmptyPartial = ""
        lastPartialChangeAt = Date.distantPast
        samplesAtPartialChange = 0
        let buffered = preStartWebChunks
            .filter { Date().timeIntervalSince($0.at) < 20 }
            .sorted { $0.seq < $1.seq }
        preStartWebChunks = []
        if let last = buffered.last { lastWebChunkSeq = last.seq }
        webChunksReceived += buffered.count
        partialSeq = 0; partialsSent = 0; partialsAcked = 0; partialRetries = 0
        lastPartialMessage = nil; lastPartialAckSeq = 0
        errorMessage = nil
        channel.start()
        startWebKeepAwake()
        logDiag("web capture recording started (keyboard mic, app mic untouched)")
        queue.async {
            self.samples = buffered.flatMap { $0.floats }
            self.streamedCount = 0
            try? self.asr.beginStream()
        }
        if !buffered.isEmpty {
            logDiag("web drained pre-start chunks=\(buffered.count) bufferedTotal=\(webChunksBufferedPreStart)")
        }
        partialText = ""
        SharedStore.partialText = ""
        renewDeadline()
        setState(.recording)
        sendSnapshot()
        partialTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.pushPartialLocked() }
        timer.resume()
        partialTimer = timer
    }

    func beginRecording() {
        if state == .paused { resumeRecording(); return }
        pendingResult = nil; SharedStore.clearResult()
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
            self.lastNonEmptyPartial = ""
            self.lastPartialChangeAt = Date.distantPast
            self.samplesAtPartialChange = 0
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
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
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
        guard isRecordingNow else { return }
        // Partial ack/retry: resend latest partial if keyboard has
        // not acked it within 0.8s (socket drop / app suspension).
        if let last = lastPartialMessage, let seq = last.seq,
           seq > lastPartialAckSeq,
           Date().timeIntervalSince(lastPartialSentAt) >= 0.8 {
            partialRetries += 1
            lastPartialSentAt = Date()
            channel.broadcast(last)
        }
        guard samples.count > streamedCount else { return }
        let chunk = Array(samples[streamedCount...])
        streamedCount = samples.count
        var partial = asr.pushStream(chunk)
        if !partial.isEmpty, partial != lastNonEmptyPartial {
            lastPartialChangeAt = Date()
            samplesAtPartialChange = samples.count
        }
        // Snapshot fallback (Rabee 2027-01-02): tinyasr's stream
        // emits only when a VAD segment closes, so continuous speech
        // freezes the partial at ~3 lines until a pause/finish.
        // Old code snapshot only when partial was EMPTY. Now also
        // when it is STALE: unchanged for >=0.7s while >=0.5s of new
        // speech audio arrived, throttled to one snapshot / 0.7s
        // (0.4.33: 1.5s cadence felt slow to Rabee; snapshot window
        // capped at 20s below to bound CPU on this queue),
        // and only while the new chunk actually contains speech
        // energy (no transcribing silence). Snapshot is used only
        // if it has MORE words — never regresses the live text.
        // Final text still comes from the full-recording pass, so
        // accuracy of the delivered result is untouched.
        let chunkRMS = chunk.isEmpty ? 0
            : sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(chunk.count))
        let stale = partial.isEmpty
            || (Date().timeIntervalSince(lastPartialChangeAt) >= 0.7
                && samples.count - samplesAtPartialChange >= 8000)
        if stale, chunkRMS > 0.004, samples.count >= 12000,
           Date().timeIntervalSince(lastSnapshotPartialAt) >= 0.7 {
            lastSnapshotPartialAt = Date()
            if let snapshot = snapshotPartialText(),
               snapshot.split(separator: " ").count
                   > partial.split(separator: " ").count {
                partial = snapshot
                lastPartialChangeAt = Date()
                samplesAtPartialChange = samples.count
            }
        }
        // Never let an empty stream tick erase live words already
        // shown (box blanked / snapshot empty 2 of 5 times).
        if !partial.isEmpty { lastNonEmptyPartial = partial }
        else { partial = lastNonEmptyPartial }
        SharedStore.partialText = partial
        DarwinNotify.post(DarwinNotify.stateChanged)
        let rms = chunk.isEmpty ? 0 : sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(chunk.count))
        partialSeq += 1
        partialsSent += 1
        let msg = ChannelMessage(type: "partial",
                                 state: SharedStore.State.recording.rawValue,
                                 text: partial,
                                 level: Double(min(1, rms * 6)),
                                 seq: partialSeq)
        lastPartialMessage = msg
        lastPartialSentAt = Date()
        channel.broadcast(msg)
        DispatchQueue.main.async { [weak self] in self?.partialText = partial }
    }

    /// Snapshot transcription for live words while the stream is
    /// between VAD segments. Up to 20s: whole recording. Beyond:
    /// last 20s window merged onto the retained partial by word
    /// overlap, so long dictation keeps updating without
    /// re-transcribing minutes of audio every 0.7s (0.4.33).
    private func snapshotPartialText() -> String? {
        let window = 320000 // 20s at 16kHz
        if samples.count <= window {
            guard let text = try? asr.transcribe(pcm: samples),
                  !text.isEmpty else { return nil }
            return text
        }
        let tail = Array(samples.suffix(window))
        guard let tailText = try? asr.transcribe(pcm: tail),
              !tailText.isEmpty else { return nil }
        let baseWords = lastNonEmptyPartial.split(separator: " ").map(String.init)
        let tailWords = tailText.split(separator: " ").map(String.init)
        guard !baseWords.isEmpty else { return tailText }
        // Longest suffix of base that is a prefix of tail.
        var overlap = 0
        for k in stride(from: min(baseWords.count, tailWords.count),
                        through: 1, by: -1) {
            if Array(baseWords.suffix(k)) == Array(tailWords.prefix(k)) {
                overlap = k
                break
            }
        }
        guard overlap > 0 else {
            // No anchor: keep retained text, append tail only if it
            // is clearly longer than what we already show.
            return tailWords.count > baseWords.count ? tailText : nil
        }
        return (baseWords + Array(tailWords.dropFirst(overlap)))
            .joined(separator: " ")
    }

    /// Pause (Rabee 2027-01-02): mic actually stops listening —
    /// native path removes the tap + disconnects input and returns
    /// to silent keep-alive (same mic-closed state as between
    /// dictations); web path's tracks are stopped by the keyboard.
    /// Samples + ASR stream + partial are RETAINED; state .paused
    /// keeps the session alive and blocks idle expiry. Resume is
    /// the mic button (start/resume command), never automatic.
    func pauseRecording() {
        guard state == .recording else { return }
        partialTimer?.cancel()
        partialTimer = nil
        renewDeadline()
        // Flush the tail into the stream so the retained partial
        // includes everything said before the pause tap.
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.samples.count > self.streamedCount {
                let chunk = Array(self.samples[self.streamedCount...])
                self.streamedCount = self.samples.count
                let partial = self.asr.pushStream(chunk)
                if !partial.isEmpty {
                    self.lastNonEmptyPartial = partial
                    SharedStore.partialText = partial
                    DispatchQueue.main.async { self.partialText = partial }
                }
            }
        }
        if !webCaptureActive && keepAliveEnabled {
            enterKeepAlive(setArmedState: false)
        } else if !webCaptureActive {
            engine.inputNode.removeTap(onBus: 0); tapInstalled = false
            engine.disconnectNodeOutput(engine.inputNode)
        }
        setState(.paused)
        sendSnapshot()
        logDiag("dictation paused micOpen=\(micOpen) web=\(webCaptureActive) partialChars=\(partialText.count)")
    }

    /// Resume a paused dictation: same samples/ASR stream, with a
    /// short silence join appended so the VAD closes the pre-pause
    /// segment and resumed words never merge into the last word.
    /// Final text is still the full-recording second pass, so
    /// spacing/punctuation across the join come from the whole
    /// dictation, delivered exactly once on finish.
    func resumeRecording() {
        guard state == .paused else { return }
        renewDeadline()
        if !webCaptureActive {
            if inKeepAlive || !micOpen {
                do { try switchToRecording() } catch {
                    fail("Could not reopen microphone: \(Self.describe(error))")
                    logDiag("resume mic switch FAILED: \(Self.describe(error)) micOpen=\(micOpen)")
                    sendSnapshot()
                    return
                }
            }
        } else {
            startWebKeepAwake()
        }
        queue.async { [weak self] in
            guard let self = self else { return }
            // 0.4s silence join (16kHz), streamed like real audio.
            self.samples.append(contentsOf: [Float](repeating: 0, count: 6400))
        }
        setState(.recording)
        sendSnapshot()
        partialTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.pushPartialLocked() }
        timer.resume()
        partialTimer = timer
        logDiag("dictation resumed micOpen=\(micOpen) web=\(webCaptureActive)")
    }

    func stopAndTranscribe() {
        // Finishing while paused delivers the retained text once.
        guard state == .recording || state == .paused else { return }
        partialTimer?.cancel()
        partialTimer = nil
        setState(.transcribing)
        let wasWebCapture = webCaptureActive
        webCaptureActive = false
        // Mic closes NOW, before transcription/ack: orange dot off
        // as soon as dictation ends, not after insert/ack timeout.
        // Web capture never opened this app's mic: nothing to close,
        // and do not arm keep-alive (that is the point of the test).
        if wasWebCapture {
            logDiag("web capture stopped chunks=\(webChunksReceived) dupes=\(webChunkDupes) preStart=\(webChunksBufferedPreStart) partialsSent=\(partialsSent) acked=\(partialsAcked) retries=\(partialRetries)")
        } else if keepAliveEnabled { enterKeepAlive(setArmedState: false) }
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
                    self.pendingResult = (text, id, Date())
                    SharedStore.resultText = text
                    SharedStore.resultID = id
                    self.renewDeadline()
                    self.setState(.done)
                    self.channel.broadcast(ChannelMessage(type: "result",
                                                          state: SharedStore.State.done.rawValue,
                                                          text: text,
                                                          id: id))
                    self.dictationCount += 1
                    self.logDiag("dictation #\(self.dictationCount) done\(wasWebCapture ? " (web capture)" : ", re-arming keep-alive")")
                    if wasWebCapture {
                        // Stay un-armed; keep awake briefly so the
                        // result inserts in-chat, stop on ack/timeout.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                            guard let self = self, self.state != .recording else { return }
                            self.stopWebKeepAwake()
                        }
                    } else if self.keepAliveEnabled {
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
        guard state == .recording || state == .paused else { return }
        partialTimer?.cancel()
        partialTimer = nil
        let wasWebCapture = webCaptureActive
        webCaptureActive = false
        if !wasWebCapture && keepAliveEnabled { enterKeepAlive(setArmedState: false) }
        queue.async { [weak self] in
            guard let self = self else { return }
            _ = self.asr.finishStream()
            self.samples = []
            self.streamedCount = 0
            DispatchQueue.main.async {
                self.partialText = ""
                SharedStore.partialText = ""
                if wasWebCapture { self.stopWebKeepAwake(); self.setState(.armed) }
                else if self.keepAliveEnabled { self.enterKeepAlive() } else { self.endSession() }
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
        // Proven 0.3.9 path: explicit native format tap.
        audioConverter = AVAudioConverter(from: nativeFormat, to: targetFormat)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: nativeFormat) { [weak self] buffer, _ in
            guard let self = self, self.isRecordingNow else { return }
            if self.audioConverter?.inputFormat.sampleRate != buffer.format.sampleRate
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
                   self.state != .recording, self.state != .paused,
                   self.state != .transcribing {
                    self.logDiag("session idle timeout (\(self.keepAliveMinutes)min window) — ending")
                    self.endSession()
                    return
                }
                if self.keepAliveEnabled, self.state == .armed || self.state == .done,
                   (self.silentPlayer?.isPlaying != true || self.micOpen) {
                    // Self-heal WITHOUT foreground: in Web Capture the
                    // playback bridge is enough; enterKeepAlive used
                    // to throw 'deferred until foreground' in a loop.
                    self.logDiag("keep-alive self-heal playerPlaying=\(self.silentPlayer?.isPlaying ?? false) micOpen=\(self.micOpen) web=\(self.webCaptureEnabled)")
                    if self.webCaptureEnabled && !self.sessionActive {
                        self.startWebKeepAwake(); self.scheduleWebArmExpiry()
                        self.inKeepAlive = self.silentPlayer?.isPlaying == true
                    } else {
                        self.enterKeepAlive()
                    }
                }
                if self.keepAliveEnabled { self.channel.start() } // deadline renewed by use, not heartbeat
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
            if self.keepAliveEnabled, self.state == .armed, self.silentPlayer?.isPlaying != true {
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
                self.silentPlayer = nil
                self.sessionActive = false
                self.tapInstalled = false
                self.enterKeepAlive()
            }
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                       object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.logDiag("app backgrounded state=\(self.state.rawValue) playerPlaying=\(self.silentPlayer?.isPlaying ?? false) micOpen=\(self.micOpen)")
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
            text: (newState == .recording || newState == .paused) ? partialText : nil))
    }

    private func fail(_ message: String) {
        errorMessage = message
        SharedStore.errorMessage = message
        channel.broadcast(ChannelMessage(type: "error", text: message))
        setState(.error)
    }
}
