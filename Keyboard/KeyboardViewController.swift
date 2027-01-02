import UIKit
import AudioToolbox

/// Full Apple-style keyboard (Arabic + English letters, numbers and
/// symbols pages, Wispr Flow look) with 🎙️ dictate and a live
/// preview window (like Telegram), ✨ enhance. Dictation happens here,
/// inside the host app: the main app owns the microphone (keyboard
/// extensions cannot use it) and talks to this panel over a localhost
/// socket (LocalChannel), with App Group state as a fallback. The main
/// app is opened only once to activate a session.
/// Key whose touch area fills the visual gaps around it (3pt each
/// side = half the 6pt column gap, 6pt top/bottom = half the 12pt
/// row gap) so fast typing never lands in a dead zone between keys
/// and drops a letter (Rabee, 2026-12-28). Expansion never crosses
/// the gap midpoint, so expanded areas tile without overlapping a
/// neighbour's frame. Visuals unchanged — only hit testing expands.
///
/// Character keys also report raw touch phases (Rabee, 2027-01-02:
/// letters felt like they overlapped/interfered, unlike Apple).
/// Root cause: characters inserted on touch-DOWN, so the first
/// contact point decided the letter with no chance to slide-correct
/// like Apple's keyboard (preview follows the finger, letter inserts
/// on release). The controller now tracks the touch, resolves the
/// candidate key by nearest centre while sliding, and inserts on
/// release — with rollover commit so fast two-thumb typing keeps
/// touch-down order.
final class ExpandedKeyButton: UIButton {
    /// Set only on character keys; function keys keep target-action.
    var onTouchDown: ((ExpandedKeyButton, CGPoint) -> Void)?
    var onTouchMove: ((ExpandedKeyButton, CGPoint) -> Void)?
    var onTouchUp: ((ExpandedKeyButton, CGPoint) -> Void)?
    var onTouchCancel: ((ExpandedKeyButton) -> Void)?

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -3, dy: -5.5).contains(point)
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if let t = touches.first { onTouchDown?(self, t.location(in: self)) }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        if let t = touches.first { onTouchMove?(self, t.location(in: self)) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        if let t = touches.first { onTouchUp?(self, t.location(in: self)) }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        onTouchCancel?(self)
    }
}

/// Stack that forwards touches in its spacing gaps to the nearest
/// expanded key, so row/column gaps are never dead zones. Nearest
/// key CENTRE always wins (previously the first hit in subview
/// order won, so at gap boundaries the wrong neighbour could take
/// the touch regardless of which key the finger was closer to).
final class KeyStackView: UIStackView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        var best: (UIView, CGFloat)?
        func scan(_ view: UIView) {
            for sub in view.subviews {
                if sub is UIButton, !sub.isHidden, sub.alpha > 0.01 {
                    let r = sub.convert(sub.bounds, to: self).insetBy(dx: -3, dy: -5.5)
                    if r.contains(point) {
                        let d = hypot(r.midX - point.x, r.midY - point.y)
                        if best == nil || d < best!.1 { best = (sub, d) }
                    }
                }
                scan(sub)
            }
        }
        scan(self)
        if let best { return best.0 }
        if let hit = super.hitTest(point, with: event), hit !== self { return hit }
        return nil
    }
}

final class EmojiCell: UICollectionViewCell {
    let label = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 30)
        label.textAlignment = .center
        label.frame = contentView.bounds
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class KeyboardViewController: UIInputViewController,
    UICollectionViewDataSource, UICollectionViewDelegateFlowLayout,
    UITextViewDelegate {
    /// Apple's original keyboard clicks via its own system sound
    /// IDs (1123 character / 1155 delete / 1156 modifier, iOS 10+):
    /// the same .caf sounds the Apple keyboard plays, no copied
    /// file. playInputClick() was silent on Rabee's iOS 27.2.1
    /// device (0.4.28/0.4.29) while Apple's keyboard clicked, so
    /// system-sound IDs are the ONLY path (no double click).
    /// AudioServices respects the silent switch; it cannot read
    /// the iOS Keyboard Clicks toggle, so HAMS has its own
    /// in-app "Key click sound" toggle (Controls, default ON),
    /// delivered over the socket + cached here, like height.
    private var keyClickSoundOn = SharedStore.keyClickSound
    private func playKeyClick(_ id: SystemSoundID = 1123) {
        guard keyClickSoundOn else { return }
        AudioServicesPlaySystemSound(id)
    }
    private func playDeleteClick() { playKeyClick(1155) }
    private func playModifierClick() { playKeyClick(1156) }
    // Apple-keyboard palette, adaptive to system Light/Dark (and the
    // host app's keyboard appearance via traitCollection): light =
    // #D1D3D9 panel / white keys / black mic circle (Wispr frames);
    // dark = #1C1C1E panel / #3A3A3C keys / white mic circle.
    private static func dyn(_ light: UIColor, _ dark: UIColor) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? dark : light }
    }
    private static let panelColor = dyn(
        UIColor(red: 0.82, green: 0.83, blue: 0.85, alpha: 1),
        UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1))
    private static let keyColor = dyn(.white,
        UIColor(red: 0.23, green: 0.23, blue: 0.24, alpha: 1))
    private static let primaryColor = dyn(.black, .white)
    private static let primaryGlyph = dyn(.white, .black)
    /// Apple function-key grey (#+=, delete, ABC, return…).
    private static let functionKeyColor = dyn(
        UIColor(red: 0.68, green: 0.71, blue: 0.76, alpha: 1),
        UIColor(red: 0.17, green: 0.17, blue: 0.18, alpha: 1))

    /// Scrollable live preview: grows with the text (Telegram-style),
    /// then scrolls internally keeping the latest words visible.
    private let previewLabel = UITextView()
    private var panelHeightConstraint: NSLayoutConstraint?
    private var previewHeightConstraint: NSLayoutConstraint?
    /// True while dictation/enhanced text should keep the box expanded;
    /// false collapses it back to the compact placeholder height.
    private var previewExpanded = false
    private var lastPreviewWidth: CGFloat = 0
    /// Glass-box auto-follow (Rabee 2027-01-02): follows latest
    /// words only while the user is at/near the bottom. Scrolling
    /// up to read earlier words pauses following — new partials
    /// must not yank the box back down; scrolling back to the
    /// bottom resumes it.
    private var previewAutoFollow = true
    /// New-word soft-blue fade (Rabee 2027-01-02: restore old
    /// behaviour — new live words appear soft blue and fade to
    /// normal over ~1s, not instant plain). Ranges into the
    /// preview text storage with their start times; mutated in
    /// place so scroll offset is never reset by the animation.
    private var previewFadeRanges: [(range: NSRange, start: Date)] = []
    private var previewFadeTimer: Timer?
    /// Character touches in flight, in touch-down order (Apple-style
    /// slide-to-correct + rollover commit, Rabee 2027-01-02).
    private final class PendingKeyTouch {
        let origin: ExpandedKeyButton
        var candidate: ExpandedKeyButton
        var alternatesActive = false
        var committed = false
        init(origin: ExpandedKeyButton) {
            self.origin = origin
            self.candidate = origin
        }
    }
    private var pendingKeyTouches: [PendingKeyTouch] = []
    private let statusLabel = UILabel()
    private let connectionLabel = UILabel()
    private let micButton = UIButton(type: .system)
    private let channel = LocalChannelClient()
    private var remoteState: SharedStore.State = .idle
    private var remotePartial: String = ""
    private var remoteError: String?
    private var lastInsertedResultID: String?
    private var pollTimer: Timer?
    private var micTapPending = false
    private var reconnectTicks = 0
    private var removeFillers = true
    // Telegram-style recording row: red-dot timer, Cancel, live waveform.
    private let recordingRow = UIStackView()
    private let timerLabel = UILabel()
    private let recordDot = UIView()
    private let cancelButton = UIButton(type: .system)
    private let waveform = UIStackView()
    private var waveformBars: [UIView] = []
    private var waveformHeights: [NSLayoutConstraint] = []
    private var waveformTimer: Timer?
    private var recordingStartedAt: Date?
    /// Elapsed dictation time excluding pauses (timer freezes paused).
    private var accumulatedElapsed: TimeInterval = 0
    private var lastDictationUIState = "idle"
    private var micLevel: Double = 0
    private let enhanceButton = UIButton(type: .system)
    /// Finish (checkmark) button — was misnamed pauseButton.
    private let finishButton = UIButton(type: .system)
    /// Real pause button (Rabee 2027-01-02): normal pause icon,
    /// circular, beside the mic, visible only during dictation.
    /// Resume is tapping the mic again.
    private let dictationPauseButton = UIButton(type: .system)
    private var ringLayers: [CAShapeLayer] = []
    private var previewBoxRef: UIVisualEffectView?
    private var pillWave: UIImageView?
    private let fogView = UIView()
    private let undoButton = UIButton(type: .system)
    private var preEnhanceText: String?
    private var enhancedText: String?
    /// Last dictated text inserted by us — Enhance targets this segment
    /// even if WhatsApp returns no/truncated documentContextBeforeInput.
    private var lastDictatedText: String?
    /// True once the host composer was actually observed containing
    /// the retained text. Send-detection only clears the preview
    /// after that, so a nil/empty documentContext (WhatsApp) never
    /// wipes the retained preview right after insertion.
    private var composerSeenRetained = false
    private var remoteVersion: String?
    private var statusUntil: Date?
    /// In-flight smart Enhance request sent to the main app (LLM lives
    /// there; the keyboard extension cannot hold it).
    private var pendingEnhance: (id: String, before: String)?
    // Full keyboard state.
    private enum KeyPage { case arabic, english, numbers, symbols, emoji }
    private var keyPage: KeyPage = .arabic
    private var lastLetterPage: KeyPage = .arabic
    private var shiftOn = false
    private var capsLock = false
    private var lastShiftTap: Date?
    private let keysContainer = KeyStackView()
    // Internal emoji panel (Rabee 2027-01-01): standard Unicode
    // emoji rendered by iOS Apple Color Emoji — no stickers, no
    // switching to Apple's keyboard. Text only, memory-light.
    private var emojiCollection: UICollectionView?
    private static func emojiRange(_ ranges: [ClosedRange<Int>]) -> [String] {
        ranges.flatMap { r in r.compactMap { Unicode.Scalar($0).map { String(Character($0)) } } }
    }
    private static let emojiCategories: [(icon: String, items: [String])] = [
        ("🕘", []), // recents, filled from defaults
        ("😀", emojiRange([0x1F600...0x1F64F, 0x1F910...0x1F92F, 0x1F970...0x1F976, 0x1F97A...0x1F97A, 0x1F9D0...0x1F9D0])),
        ("👋", emojiRange([0x1F440...0x1F450, 0x1F466...0x1F478, 0x1F47C...0x1F487, 0x1F64B...0x1F64F, 0x1F918...0x1F91F, 0x1F926...0x1F937, 0x1F9D1...0x1F9DD])),
        ("🐶", emojiRange([0x1F400...0x1F43F, 0x1F980...0x1F9AE, 0x1FAB0...0x1FAB6, 0x1F330...0x1F33F, 0x1F340...0x1F344])),
        ("🍔", emojiRange([0x1F34A...0x1F37F, 0x1F950...0x1F96F, 0x1F9C0...0x1F9C0, 0x2615...0x2615])),
        ("⚽", emojiRange([0x1F3A0...0x1F3FA, 0x1F938...0x1F93E, 0x26BD...0x26BE])),
        ("✈️", emojiRange([0x1F680...0x1F6C5, 0x1F6D1...0x1F6D2, 0x1F6EB...0x1F6EC, 0x2708...0x2708])),
        ("💡", emojiRange([0x1F4A1...0x1F4FF, 0x1F50A...0x1F53D, 0x1F9E0...0x1F9E6, 0x231A...0x231B, 0x23F0...0x23F0])),
        ("🔣", emojiRange([0x2764...0x2764, 0x1F493...0x1F49F, 0x1F4AF...0x1F4AF, 0x203C...0x203C, 0x2049...0x2049, 0x2B50...0x2B50, 0x2728...0x2728, 0x1F525...0x1F525, 0x1F4A5...0x1F4A5, 0x1F4A6...0x1F4A6, 0x1F4A9...0x1F4A9])),
        ("🏳️", ["🇸🇦","🇸🇾","🇱🇧","🇯🇴","🇵🇸","🇪🇬","🇮🇶","🇦🇪","🇶🇦","🇰🇼","🇧🇭","🇴🇲","🇾🇪","🇲🇦","🇩🇿","🇹🇳","🇱🇾","🇸🇩","🇹🇷","🇺🇸","🇬🇧","🇨🇦","🇦🇺","🇩🇪","🇫🇷","🇪🇸","🇮🇹","🇳🇱","🇸🇪","🇨🇭","🇯🇵","🇰🇷","🇨🇳","🇮🇳","🇵🇰","🇧🇷","🇲🇽","🇷🇺","🇺🇦","🏳️","🏴","🚩","🏁"]),
    ]
    private var recentEmoji: [String] {
        get { UserDefaults.standard.stringArray(forKey: "vk.recentEmoji") ?? [] }
        set { UserDefaults.standard.set(Array(newValue.prefix(36)), forKey: "vk.recentEmoji") }
    }
    private func emojiItems(section: Int) -> [String] {
        section == 0 ? recentEmoji : Self.emojiCategories[section].items
    }
    private var deleteRepeatTimer: Timer?
    private let charPreview = UILabel()
    private let charPreviewShadow = UIView()
    /// Subtle Apple-style haptic when alternates/diacritics pop.
    private let popupHaptic = UIImpactFeedbackGenerator(style: .soft)
    // Apple-style long-press alternates + diacritics popup.
    private let alternatesPopup = UIView()
    private var alternateLabels: [UILabel] = []
    private var alternateValues: [String] = []
    private var alternateSelected = 0
    private var longPressBase: String?
    // EXPERIMENTAL WKWebView in-keyboard capture (off by default;
    // session architecture is the fallback). Toggle in app Settings.
    private let webCapture = WebAudioCapture()
    private var webExperimentOn: Bool {
        get { UserDefaults.standard.bool(forKey: "vk.webCaptureExperiment") }
        set { UserDefaults.standard.set(newValue, forKey: "vk.webCaptureExperiment") }
    }
    private var webRecording = false
    private var webPaused = false
    /// Web audio chunks captured while the socket was down / app
    /// suspended; flushed in order on reconnect so speech is never
    /// silently dropped (text only in app backup, 2026-12-28).
    private var pendingWebAudio: [(msg: ChannelMessage, at: Date)] = []
    private var webChunkSeq = 0
    private var webChunksSent = 0
    private var webChunksAcked = 0
    private var webWatchdog: Timer?
    private var webSawPartial = false
    /// User-dragged keyboard height adjustment (points added to the
    /// keys area), persisted in the keyboard's own defaults.
    /// Height set inside the HAMS app only (shared defaults);
    /// no drag handle ever appears on the real keyboard.
    private var heightDelta: CGFloat = CGFloat(SharedStore.keyboardHeightDelta)
    private var lastRebuiltDelta: CGFloat = 0
    private var lastActivitySent = Date.distantPast
    /// Mic start sent but not yet confirmed by the app (state/partial).
    /// A stale socket (app suspended/expired) used to swallow the tap
    /// silently; the watchdog below self-heals instead.
    private var startAckPending = false
    private var startRetryCount = 0
    private var ownVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        webCapture.attach(to: view)
        webCapture.onAudio = { [weak self] data, rms in
            guard let self = self, self.webRecording, !self.webPaused else { return }
            self.micLevel = min(1, rms * 6)
            self.webChunkSeq += 1
            self.webChunksSent += 1
            let msg = ChannelMessage(type: "webAudio",
                text: data.base64EncodedString(), level: self.micLevel,
                seq: self.webChunkSeq)
            // Always buffer until chunkAck; watchdog resends unacked
            // (app dedups by seq). Cap ~60s of chunks.
            if self.pendingWebAudio.count < 1500 {
                self.pendingWebAudio.append((msg, Date()))
            }
            if self.channel.isConnected {
                self.channel.send(msg)
            } else {
                self.channel.connect()
            }
        }
        webCapture.onEvent = { [weak self] event in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.channel.send(ChannelMessage(type: "diag", text: event))
                if event.hasPrefix("web capture error") {
                    self.webRecording = false
                    self.webPaused = false
                    self.remoteState = .idle
                    self.showStatus("Web capture failed — turn it off in HAMS Settings")
                    self.refreshStatus()
                }
            }
        }
        channel.onMessage = { [weak self] message in
            DispatchQueue.main.async { self?.handle(message) }
        }
        channel.onConnectionChange = { [weak self] connected in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if connected {
                    if self.webExperimentOn {
                        self.channel.send(ChannelMessage(type: "command", command: "webArm"))
                    }
                    if !self.pendingWebAudio.isEmpty {
                        if self.webRecording, !self.webPaused {
                            self.channel.send(ChannelMessage(type: "command", command: "webStart"))
                        }
                        for entry in self.pendingWebAudio { self.channel.send(entry.msg) }
                    }
                }
                if !connected {
                    // Never lose a paused/recording dictation on a
                    // socket drop: snapshot on reconnect restores it.
                    if !self.webRecording, self.remoteState != .paused,
                       self.remoteState != .recording {
                        self.remoteState = .idle
                    }
                    if let pending = self.pendingEnhance {
                        self.pendingEnhance = nil
                        let enhanced = RuleBasedEnhancer(
                            removeFillers: self.removeFillers).enhance(pending.before)
                        self.applyEnhanced(before: pending.before,
                                           enhanced: enhanced, mode: "timeout")
                    }
                }
                self.refreshStatus()
            }
        }
        DarwinNotify.observe(DarwinNotify.stateChanged) { [weak self] in
            DispatchQueue.main.async { self?.refreshStatus() }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        heightDelta = CGFloat(SharedStore.keyboardHeightDelta)
        lastRebuiltDelta = heightDelta
        rebuildKeys()
        updatePanelHeight(animated: false, recording: dictationActive)
        channel.connect()
        // Keyboard appearance counts as use: renew the app session
        // idle deadline (queued/flushed on connect if needed).
        channel.send(ChannelMessage(type: "activity", command: "keyboardVisible"))
        lastActivitySent = Date()
        if webExperimentOn {
            channel.send(ChannelMessage(type: "command", command: "webArm"))
        }
        refreshStatus()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if !self.channel.isConnected {
                // Periodically drop a stuck connection attempt and retry,
                // so an armed session is picked up without reopening.
                self.reconnectTicks += 1
                if self.reconnectTicks >= 4 {
                    self.reconnectTicks = 0
                    self.channel.disconnect()
                }
                self.channel.connect()
            } else {
                self.reconnectTicks = 0
                // Ask for a snapshot (state + latest partial) regularly,
                // so the preview catches up even if a partial was missed.
                self.channel.send(ChannelMessage(type: "command", command: "ping"))
            }
            self.detectComposerSent()
            self.refreshStatus()
        }
    }

    /// After Rabee sends the message, the composer empties and our
    /// dictated text is no longer the tail of the context: clear the
    /// preview, undo/enhance state, and collapse to compact idle.
    private func detectComposerSent() {
        guard effectiveState != .recording, effectiveState != .paused,
              effectiveState != .transcribing,
              let last = lastDictatedText, !last.isEmpty else { return }
        let context = textDocumentProxy.documentContextBeforeInput ?? ""
        if context.hasSuffix(last) {
            composerSeenRetained = true
            return
        }
        // Retained preview clears only when Send is actually detected:
        // composer previously held our text and now no longer does.
        // Empty/nil context alone proves nothing (WhatsApp truncates).
        guard composerSeenRetained else { return }
        lastDictatedText = nil
        preEnhanceText = nil
        enhancedText = nil
        composerSeenRetained = false
        undoButton.isHidden = true
        clearPreview()
    }

    private func clearPreview() {
        previewExpanded = false
        previewAutoFollow = true
        previewLabel.text = ""
        previewLabel.textColor = .label
        // Small waveform icon inside the orange pill (Wispr frame),
        // created once — clearPreview() runs after every send.
        if pillWave == nil, let previewBox = previewBoxRef {
            let wave = UIImageView(image: UIImage(systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)))
            wave.tintColor = .label
            wave.translatesAutoresizingMaskIntoConstraints = false
            previewBox.contentView.addSubview(wave)
            NSLayoutConstraint.activate([
                wave.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 14),
                wave.centerYAnchor.constraint(equalTo: previewBox.centerYAnchor),
            ])
            pillWave = wave
        }
        pillWave?.isHidden = false
        updatePanelHeight(animated: true, recording: false)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) else { return }
        // Dynamic UIColors update themselves; CGColors do not.
        previewBoxRef?.layer.borderColor = UIColor.separator.withAlphaComponent(0.6).cgColor
        recordingRow.layer.borderColor = UIColor.separator.withAlphaComponent(0.6).cgColor
        for ring in ringLayers {
            ring.fillColor = UIColor.label.withAlphaComponent(0.08).cgColor
            ring.strokeColor = UIColor.label.withAlphaComponent(0.15).cgColor
        }
        view.setNeedsDisplay()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Host switch while PAUSED keeps the dictation retained in
        // the app; returning to any keyboard shows paused + text.
        if webRecording, !webPaused { stopWebDictation() }
        else if webExperimentOn, !webPaused {
            channel.send(ChannelMessage(type: "command", command: "webDisarm"))
        }
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func handle(_ message: ChannelMessage) {
        if let flag = message.removeFillers { removeFillers = flag }
        // Keyboard height chosen in the app arrives over the socket
        // (App Group suite does not cross under free re-signing).
        // Cache it in the extension's own defaults so the next
        // appearance starts at this height before connecting.
        // Snapshots repeat on every ping: act only on real change.
        if let delta = message.keyboardHeightDelta,
           abs(CGFloat(delta) - heightDelta) > 0.5 {
            SharedStore.keyboardHeightDelta = delta
            heightDelta = CGFloat(SharedStore.keyboardHeightDelta)
            lastRebuiltDelta = heightDelta
            rebuildKeys()
            updatePanelHeight(animated: true, recording: dictationActive)
        }
        if let click = message.keyClickSound, click != keyClickSoundOn {
            keyClickSoundOn = click
            SharedStore.keyClickSound = click
        }
        if let web = message.webCaptureEnabled, web != webExperimentOn {
            webExperimentOn = web
            if web { channel.send(ChannelMessage(type: "command", command: "webArm")) }
        }
        if let v = message.version { remoteVersion = v }
        if let raw = message.state, let parsed = SharedStore.State(rawValue: raw) {
            remoteState = parsed
            if parsed == .recording || parsed == .paused || parsed == .transcribing || parsed == .error {
                startAckPending = false
                startRetryCount = 0
            }
        }
        switch message.type {
        case "chunkAck":
            if let seq = message.seq {
                let before = pendingWebAudio.count
                pendingWebAudio.removeAll { ($0.msg.seq ?? 0) <= seq }
                webChunksAcked += before - pendingWebAudio.count
            }
        case "partial":
            if let seq = message.seq {
                channel.send(ChannelMessage(type: "partialAck", seq: seq))
            }
            // Only a NON-empty partial counts: empty partials used to
            // stop the watchdog while the box stayed blank.
            if !(message.text ?? "").isEmpty { webSawPartial = true }
            remotePartial = message.text ?? ""
            // A pause-flush partial must not un-pause the UI.
            if remoteState != .paused { remoteState = .recording }
            if let level = message.level { micLevel = level }
            if !remotePartial.isEmpty, previewLabel.text != remotePartial {
                self.setPreviewTextGradually(remotePartial)
                self.previewExpanded = true
                self.updatePanelHeight(animated: true, recording: true)
                self.scrollPreviewToLatest()
            }
        case "result":
            remotePartial = ""
            insertResult(text: message.text, id: message.id)
        case "error":
            remoteError = message.text
            remoteState = .error
        case "enhancePartial":
            // Instant deterministic enhance; smart refine still coming.
            if let pending = pendingEnhance, message.id == pending.id,
               let instant = message.text, instant != pending.before {
                applyEnhanced(before: pending.before, enhanced: instant,
                              mode: "rules-instant")
                pendingEnhance = (id: pending.id, before: instant)
                enhanceButton.isEnabled = false
            }
        case "enhanceResult":
            if let pending = pendingEnhance, message.id == pending.id,
               let enhanced = message.text {
                pendingEnhance = nil
                // Only refine if the instant text is still in place
                // (not sent/edited meanwhile).
                if lastDictatedText == pending.before {
                    applyEnhanced(before: pending.before, enhanced: enhanced,
                                  mode: message.enhanceMode ?? "rules")
                } else {
                    enhanceButton.isEnabled = true
                    stopEnhanceShimmer()
                }
            }
        case "state":
            if remoteState != .recording, remoteState != .paused { remotePartial = "" }
            if let text = message.text,
               remoteState == .recording || remoteState == .paused, !text.isEmpty {
                // Snapshot recovery path must reach the preview too
                // (it previously only set remotePartial: box stayed
                // blank while text sat in the app backup).
                webSawPartial = true
                remotePartial = text
                if previewLabel.text != text {
                    setPreviewTextGradually(text)
                    previewExpanded = true
                    updatePanelHeight(animated: true, recording: true)
                    scrollPreviewToLatest()
                }
            }
        default:
            break
        }
        refreshStatus()
    }

    /// Live text: new words soft blue fading to normal over
    /// ~1.1s (old behaviour restored, Rabee 2027-01-02). The
    /// 0.4.32 direct render made words appear instant/plain.
    /// Rendered DIRECTLY — the old
    /// 0.45s crossDissolve transition on every partial (plus a
    /// delayed text replacement 0.9s later) reset the scroll offset
    /// and fought manual scrolling, so the box looked stalled /
    /// unscrollable on long dictation (Rabee 2027-01-02). Scroll
    /// position is preserved unless auto-following the bottom.
    private func setPreviewTextGradually(_ text: String) {
        guard previewLabel.text != text else { return }
        let oldText = previewLabel.text ?? ""
        let oldWords = oldText.split(separator: " ").count
        let words = text.split(separator: " ", omittingEmptySubsequences: false)
        let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .right
        let softBlue = UIColor(red: 0.35, green: 0.65, blue: 1.0, alpha: 1)
        let result = NSMutableAttributedString()
        var newRange: NSRange?
        for (i, word) in words.enumerated() {
            if i > 0 { result.append(NSAttributedString(string: " ")) }
            let isNew = i >= oldWords
            let start = result.length
            result.append(NSAttributedString(string: String(word), attributes: [
                .font: UIFont.systemFont(ofSize: 17),
                .foregroundColor: isNew ? softBlue : UIColor.label,
                .paragraphStyle: paragraph,
            ]))
            if isNew {
                if newRange == nil {
                    newRange = NSRange(location: start, length: result.length - start)
                } else {
                    newRange!.length = result.length - newRange!.location
                }
            }
        }
        let savedOffset = previewLabel.contentOffset
        previewLabel.attributedText = result
        previewLabel.textColor = .label
        if let newRange, newRange.length > 0 {
            previewFadeRanges.append((range: newRange, start: Date()))
            startPreviewFadeTimer()
        }
        if previewAutoFollow {
            previewLabel.layoutIfNeeded()
            scrollPreviewToLatest()
        } else {
            // Reading earlier words: keep exactly where he is.
            previewLabel.setContentOffset(savedOffset, animated: false)
        }
        flashPreviewScrollIndicatorIfNeeded()
    }

    /// Fade newly added words soft blue -> label over ~1.1s.
    /// Mutates text-storage attributes in place (no re-render,
    /// no scroll reset, no flicker).
    private func startPreviewFadeTimer() {
        guard previewFadeTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = Date()
            let storage = self.previewLabel.textStorage
            let label = UIColor.label.resolvedColor(with: self.traitCollection)
            var lr: CGFloat = 0, lg: CGFloat = 0, lb: CGFloat = 0, la: CGFloat = 0
            label.getRed(&lr, green: &lg, blue: &lb, alpha: &la)
            self.previewFadeRanges.removeAll { item in
                let t = now.timeIntervalSince(item.start) / 1.1
                guard item.range.location + item.range.length <= storage.length
                else { return true }
                if t >= 1 {
                    storage.addAttribute(.foregroundColor, value: UIColor.label,
                                         range: item.range)
                    return true
                }
                let eased = 1 - pow(1 - CGFloat(t), 2) // ease-out
                let colour = UIColor(
                    red: 0.35 + (lr - 0.35) * eased,
                    green: 0.65 + (lg - 0.65) * eased,
                    blue: 1.0 + (lb - 1.0) * eased, alpha: 1)
                storage.addAttribute(.foregroundColor, value: colour,
                                     range: item.range)
                return false
            }
            if self.previewFadeRanges.isEmpty {
                self.previewFadeTimer?.invalidate()
                self.previewFadeTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        previewFadeTimer = timer
    }

    /// Make scrollability VISIBLE: flash the indicator whenever
    /// the text overflows the capped box (iOS otherwise only
    /// shows it mid-drag, so Rabee never saw scroll existed).
    private func flashPreviewScrollIndicatorIfNeeded() {
        previewLabel.layoutIfNeeded()
        if previewLabel.contentSize.height > previewLabel.bounds.height + 4 {
            previewLabel.flashScrollIndicators()
        }
    }

    private func insertResult(text: String?, id: String?) {
        if let id = id {
            // Ack first (even for empty text) so the app can close the
            // mic/session in per-dictation mode.
            channel.send(ChannelMessage(type: "ack", id: id))
            guard id != lastInsertedResultID else { return }
            lastInsertedResultID = id
        }
        guard let text = text, !text.isEmpty else { return }
        lastDictatedText = text
        composerSeenRetained = false
        textDocumentProxy.insertText(text)
        // Retained in the preview box (synced with composer) so
        // Enhance can still work on it; cleared on host Send only.
        previewLabel.text = text
        previewLabel.textColor = .label
        previewExpanded = true
        previewAutoFollow = true
        updatePanelHeight(animated: true, recording: false)
        scrollPreviewToLatest()
        flashPreviewScrollIndicatorIfNeeded()
    }

    // MARK: - UI

    private func buildUI() {
        // Wispr Flow clone (Rabee frames, 2026-12-27): light grey
        // panel, rounded corners, orange pill, black/white circles.
        view.backgroundColor = Self.panelColor
        view.layer.cornerRadius = 24
        view.layer.cornerCurve = .continuous
        view.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        view.clipsToBounds = true
        let panelHeight = view.heightAnchor.constraint(equalToConstant: 388 + heightDelta)
        // Below required so the system can still resize the keyboard;
        // high enough to win over the default keyboard height.
        panelHeight.priority = UILayoutPriority(999)
        panelHeight.isActive = true
        panelHeightConstraint = panelHeight
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
        ])
        // Live preview window: Telegram-composer-like glass box —
        // translucent blur material, continuous rounded corners, hairline
        // border + soft shadow, adaptive to light/dark.
        let previewBox = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial)) // glass
        previewBoxRef = previewBox
        previewBox.contentView.backgroundColor = UIColor.white.withAlphaComponent(0.08) // clear glass, no orange
        previewBox.layer.cornerRadius = 24
        previewBox.layer.cornerCurve = .continuous
        previewBox.clipsToBounds = true
        previewBox.layer.borderWidth = 0.5
        previewBox.layer.borderColor = UIColor.separator.withAlphaComponent(0.6).cgColor
        previewBox.layer.shadowColor = UIColor.black.cgColor
        previewBox.layer.shadowOpacity = 0.22
        previewBox.layer.shadowRadius = 18
        previewBox.layer.shadowOffset = CGSize(width: 0, height: 6)
        // Foggy glow layer inside the glass box (Telegram): soft blue
        // radial wash that slowly builds and breathes while listening.
        fogView.isUserInteractionEnabled = false
        fogView.alpha = 0
        fogView.translatesAutoresizingMaskIntoConstraints = false
        let fog = CAGradientLayer()
        fog.type = .radial
        fog.colors = [UIColor.clear.cgColor,
                      UIColor.clear.cgColor,
                      UIColor.clear.cgColor]
        fog.locations = [0, 0.55, 1]
        fog.startPoint = CGPoint(x: 0.5, y: 0.5)
        fog.endPoint = CGPoint(x: 1, y: 1)
        fogView.layer.addSublayer(fog)
        previewBox.contentView.addSubview(fogView)
        NSLayoutConstraint.activate([
            fogView.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor),
            fogView.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor),
            fogView.topAnchor.constraint(equalTo: previewBox.topAnchor),
            fogView.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor),
        ])
        previewLabel.font = .systemFont(ofSize: 17)
        previewLabel.textAlignment = .right
        previewLabel.isEditable = false
        previewLabel.isSelectable = false
        previewLabel.isScrollEnabled = true
        previewLabel.isUserInteractionEnabled = true
        previewLabel.delegate = self
        // Subtle indicator so long text visibly scrolls (Rabee
        // 2027-01-02: box had no scroll to review earlier words).
        previewLabel.showsVerticalScrollIndicator = true
        previewLabel.indicatorStyle = .default
        previewLabel.backgroundColor = .clear
        previewLabel.textContainerInset = .zero
        previewLabel.textContainer.lineFragmentPadding = 0
        previewLabel.text = ""
        previewLabel.textColor = .secondaryLabel
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewBox.contentView.addSubview(previewLabel)
        NSLayoutConstraint.activate([
            previewLabel.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 12),
            previewLabel.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -12),
            previewLabel.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 8),
            previewLabel.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -8),
        ])
        connectionLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        connectionLabel.textAlignment = .right
        connectionLabel.translatesAutoresizingMaskIntoConstraints = false
        previewBox.contentView.addSubview(connectionLabel)
        NSLayoutConstraint.activate([
            connectionLabel.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 6),
            connectionLabel.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -12),
        ])
        let previewHeight = previewBox.heightAnchor.constraint(equalToConstant: 44)
        previewHeight.isActive = true
        previewHeightConstraint = previewHeight
        previewBox.isHidden = true // appears only when recording starts
        stack.addArrangedSubview(previewBox)

        // Telegram-style recording row (visible only while recording):
        // 🔴 0:07   waveform bars   Cancel
        recordingRow.axis = .horizontal
        recordingRow.spacing = 10
        recordingRow.alignment = .center
        recordingRow.semanticContentAttribute = .forceRightToLeft
        // Telegram timer exactly: small blinking red dot + counter
        // «0:16,66» (minutes:seconds,hundredths), label colour.
        recordDot.backgroundColor = .systemRed
        recordDot.layer.cornerRadius = 4
        recordDot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        recordDot.heightAnchor.constraint(equalToConstant: 8).isActive = true
        recordingRow.addArrangedSubview(recordDot)
        timerLabel.font = .monospacedDigitSystemFont(ofSize: 16, weight: .regular)
        timerLabel.textColor = .label
        timerLabel.text = "0:00,00"
        recordingRow.addArrangedSubview(timerLabel)
        waveform.axis = .horizontal
        waveform.spacing = 3
        waveform.alignment = .center
        waveform.distribution = .fillEqually
        for _ in 0..<24 {
            let bar = UIView()
            bar.backgroundColor = .label
            bar.layer.cornerRadius = 2
            let h = bar.heightAnchor.constraint(equalToConstant: 6)
            h.isActive = true
            waveformHeights.append(h)
            waveformBars.append(bar)
            waveform.addArrangedSubview(bar)
        }
        waveform.isHidden = false // Wispr centre black waveform bars
        recordingRow.addArrangedSubview(waveform)
        // Wispr top-left white circle X = cancel.
        cancelButton.setImage(UIImage(systemName: "xmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)), for: .normal)
        cancelButton.tintColor = .label
        cancelButton.backgroundColor = Self.keyColor
        cancelButton.layer.cornerRadius = 22
        cancelButton.layer.cornerCurve = .continuous
        cancelButton.clipsToBounds = true
        cancelButton.layer.borderWidth = 0.5
        cancelButton.layer.borderColor = UIColor.separator.withAlphaComponent(0.5).cgColor
        cancelButton.layer.shadowColor = UIColor.black.cgColor
        cancelButton.layer.shadowOpacity = 0.15
        cancelButton.layer.shadowRadius = 4
        cancelButton.layer.shadowOffset = CGSize(width: 0, height: 1)
        cancelButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
        cancelButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        recordingRow.addArrangedSubview(cancelButton)
        recordingRow.heightAnchor.constraint(equalToConstant: 52).isActive = true
        recordingRow.backgroundColor = .clear
        recordingRow.layer.cornerRadius = 22
        recordingRow.layer.cornerCurve = .continuous
        recordingRow.layer.borderWidth = 0
        recordingRow.layer.borderColor = UIColor.separator.withAlphaComponent(0.6).cgColor
        recordingRow.isLayoutMarginsRelativeArrangement = true
        recordingRow.layoutMargins = UIEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
        recordingRow.isHidden = true
        stack.addArrangedSubview(recordingRow)

        // Control row (Wispr frames): sliders top-left, Ai Enhance,
        // undo, black mic circle top-right.
        let buttons = UIStackView()
        buttons.axis = .horizontal
        buttons.spacing = 10
        buttons.distribution = .fill
        buttons.semanticContentAttribute = .forceLeftToRight

        let sliders = UIButton(type: .system)
        sliders.setImage(UIImage(systemName: "slider.horizontal.3",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)), for: .normal)
        sliders.tintColor = .label
        sliders.accessibilityLabel = "HAMS settings"
        sliders.widthAnchor.constraint(equalToConstant: 48).isActive = true
        sliders.heightAnchor.constraint(equalToConstant: 48).isActive = true
        sliders.addTarget(self, action: #selector(slidersTapped), for: .touchUpInside)
        buttons.addArrangedSubview(sliders)

        // Smart Enhance only (Rabee final spec): compact champagne
        // sparkles button, premium minimal — no text label, no modes.
        enhanceButton.setImage(UIImage(systemName: "sparkles", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)), for: .normal)
        enhanceButton.tintColor = UIColor(red: 0.78, green: 0.64, blue: 0.42, alpha: 1) // champagne
        enhanceButton.accessibilityLabel = "Smart Enhance"
        enhanceButton.backgroundColor = Self.keyColor
        enhanceButton.layer.cornerRadius = 22
        enhanceButton.layer.borderWidth = 0.5
        enhanceButton.layer.borderColor = UIColor(red: 0.78, green: 0.64, blue: 0.42, alpha: 0.45).cgColor
        enhanceButton.layer.shadowColor = UIColor.black.cgColor
        enhanceButton.layer.shadowOpacity = 0.18
        enhanceButton.layer.shadowRadius = 6
        enhanceButton.layer.shadowOffset = CGSize(width: 0, height: 2)
        enhanceButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
        enhanceButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        enhanceButton.addTarget(self, action: #selector(enhanceTapped), for: .touchUpInside)
        buttons.addArrangedSubview(enhanceButton)
        undoButton.setImage(UIImage(systemName: "arrow.uturn.backward", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .regular)), for: .normal)
        undoButton.titleLabel?.font = .systemFont(ofSize: 22, weight: .semibold)
        undoButton.setTitleColor(.label, for: .normal)
        undoButton.backgroundColor = Self.keyColor
        undoButton.layer.cornerRadius = 20
        undoButton.isHidden = true
        undoButton.widthAnchor.constraint(equalToConstant: 48).isActive = true
        undoButton.heightAnchor.constraint(equalToConstant: 40).isActive = true
        undoButton.addTarget(self, action: #selector(undoEnhanceTapped), for: .touchUpInside)
        buttons.addArrangedSubview(undoButton)
        let controlSpacer = UIView()
        controlSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttons.addArrangedSubview(controlSpacer)

        // Wispr idle: black circle mic (top-right in frames).
        micButton.setImage(UIImage(systemName: "mic.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .regular)), for: .normal)
        micButton.tintColor = Self.primaryGlyph
        micButton.setTitleColor(Self.primaryGlyph, for: .normal)
        micButton.backgroundColor = Self.primaryColor
        micButton.layer.cornerRadius = 24
        micButton.layer.shadowColor = UIColor.black.cgColor
        micButton.layer.shadowOpacity = 0.35
        micButton.layer.shadowRadius = 10
        micButton.layer.shadowOffset = CGSize(width: 0, height: 3)
        micButton.widthAnchor.constraint(equalToConstant: 48).isActive = true
        micButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        micButton.addTarget(self, action: #selector(micTapped), for: .touchUpInside)
        // Pause beside the mic (left of it), only during dictation:
        // normal pause icon, circular, key-grey so mic/finish stay
        // the primary black/white circles.
        dictationPauseButton.setImage(UIImage(systemName: "pause.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
        dictationPauseButton.tintColor = .label
        dictationPauseButton.accessibilityLabel = "Pause dictation"
        dictationPauseButton.backgroundColor = Self.keyColor
        dictationPauseButton.layer.cornerRadius = 24
        dictationPauseButton.layer.borderWidth = 0.5
        dictationPauseButton.layer.borderColor = UIColor.separator.withAlphaComponent(0.5).cgColor
        dictationPauseButton.layer.shadowColor = UIColor.black.cgColor
        dictationPauseButton.layer.shadowOpacity = 0.18
        dictationPauseButton.layer.shadowRadius = 6
        dictationPauseButton.layer.shadowOffset = CGSize(width: 0, height: 2)
        dictationPauseButton.widthAnchor.constraint(equalToConstant: 48).isActive = true
        dictationPauseButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        dictationPauseButton.isHidden = true
        dictationPauseButton.addTarget(self, action: #selector(dictationPauseTapped), for: .touchUpInside)
        buttons.addArrangedSubview(dictationPauseButton)
        buttons.addArrangedSubview(micButton)
        // Wispr recording: black circle, white check = finish/stop
        // (also finishes a PAUSED dictation, delivering retained text).
        finishButton.setImage(UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .regular)), for: .normal)
        finishButton.tintColor = Self.primaryGlyph
        finishButton.titleLabel?.font = .systemFont(ofSize: 18)
        finishButton.setTitleColor(Self.primaryGlyph, for: .normal)
        finishButton.backgroundColor = Self.primaryColor
        finishButton.layer.cornerRadius = 24
        finishButton.widthAnchor.constraint(equalToConstant: 48).isActive = true
        finishButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        finishButton.isHidden = true
        finishButton.accessibilityLabel = "Finish dictation"
        finishButton.addTarget(self, action: #selector(finishTapped), for: .touchUpInside)
        buttons.addArrangedSubview(finishButton)

        buttons.alignment = .center
        buttons.heightAnchor.constraint(equalToConstant: 48).isActive = true
        stack.addArrangedSubview(buttons)

        // Full Apple-style keys (Arabic / English / numbers / symbols).
        keysContainer.axis = .vertical
        keysContainer.spacing = 11
        keysContainer.isMultipleTouchEnabled = true
        view.isMultipleTouchEnabled = true
        keysContainer.semanticContentAttribute = .forceLeftToRight
        stack.addArrangedSubview(keysContainer)
        rebuildKeys()

        // v0.3.2: no corner status text («Tap to dictate» removed).
        statusLabel.isHidden = true
    }

    /// Space bar branded like Flow in the reference video: elegant
    /// letterspaced «HAMS» + waveform mark in GREY tones only
    /// (no gold, no orange — orange is the live-text pill only).
    private func makeSpaceKey() -> UIButton {
        let button = ExpandedKeyButton(type: .system)
        button.isMultipleTouchEnabled = true
        button.isExclusiveTouch = false
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "waveform",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        config.imagePadding = 7
        config.attributedTitle = AttributedString("HAMS", attributes: AttributeContainer([
            .font: UIFont.systemFont(ofSize: 17, weight: .regular),
            .kern: 3.5,
            .foregroundColor: UIColor.secondaryLabel,
        ]))
        button.configuration = config
        button.tintColor = .secondaryLabel
        button.backgroundColor = Self.keyColor
        button.layer.cornerRadius = 8.5
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        button.heightAnchor.constraint(equalToConstant: 43 + heightDelta / 5).isActive = true
        return button
    }

    // MARK: - Full Apple-style keyboard

    // Apple iPhone keyboard metrics LITERALLY (Rabee 2027-01-02:
    // dimensions must match Apple original exactly; supersedes
    // 0.4.33 bigger-keys experiment): row height 43, horizontal
    // gap 6, row gap 11, side padding 6, corner radius 8.5.
    // Arabic 11-key row on 440pt: (440-12-60)/11 = 33.45pt wide,
    // matching Apple kit 33.47 and his Arabic photo (~33.9).
    // Resize delta applies on top of this Apple base only.
    private func makeKey(_ title: String, function: Bool = false,
                         fontSize: CGFloat = 22) -> UIButton {
        let button = ExpandedKeyButton(type: .system)
        button.isMultipleTouchEnabled = true
        button.isExclusiveTouch = false
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: fontSize, weight: .regular)
        button.setTitleColor(.label, for: .normal)
        button.backgroundColor = function ? Self.functionKeyColor : Self.keyColor
        button.layer.cornerRadius = 8.5
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.25
        button.layer.shadowRadius = 0
        button.layer.shadowOffset = CGSize(width: 0, height: 1)
        button.heightAnchor.constraint(equalToConstant: 43 + heightDelta / 5).isActive = true
        return button
    }

    private func keyRow(_ keys: [UIButton], insets: (CGFloat, CGFloat) = (0, 0)) -> UIStackView {
        let row = KeyStackView(arrangedSubviews: keys)
        row.axis = .horizontal
        row.spacing = 6
        row.distribution = .fillEqually
        row.semanticContentAttribute = .forceLeftToRight
        if insets.0 > 0 || insets.1 > 0 {
            row.isLayoutMarginsRelativeArrangement = true
            row.layoutMargins = UIEdgeInsets(top: 0, left: insets.0, bottom: 0, right: insets.1)
        }
        return row
    }

    /// Apple-style character preview bubble above the pressed key.
    private func showCharPreview(for key: UIButton) {
        guard let text = key.accessibilityLabel, text.count == 1 else { return }
        charPreview.text = text
        charPreview.font = .systemFont(ofSize: 36, weight: .regular)
        charPreview.textAlignment = .center
        charPreview.textColor = .label
        // Medium-grey fill in dark mode, white in light (Apple photo).
        charPreview.backgroundColor = Self.dyn(.white,
            UIColor(red: 0.33, green: 0.33, blue: 0.34, alpha: 1))
        // Apple preview: soft continuous rounded corners. The label
        // must clip to the radius (it rendered square before); the
        // soft shadow lives on a separate view behind it, since
        // clipping would kill the label's own shadow.
        charPreview.layer.cornerRadius = 14
        charPreview.layer.cornerCurve = .continuous
        charPreview.clipsToBounds = true
        charPreviewShadow.backgroundColor = charPreview.backgroundColor
        charPreviewShadow.layer.cornerRadius = 14
        charPreviewShadow.layer.cornerCurve = .continuous
        charPreviewShadow.layer.shadowColor = UIColor.black.cgColor
        charPreviewShadow.layer.shadowOpacity = 0.25
        charPreviewShadow.layer.shadowOffset = CGSize(width: 0, height: 3)
        charPreviewShadow.layer.shadowRadius = 6
        charPreviewShadow.isUserInteractionEnabled = false
        if charPreviewShadow.superview == nil { view.addSubview(charPreviewShadow) }
        if charPreview.superview == nil { view.addSubview(charPreview) }
        let f = key.convert(key.bounds, to: view)
        // Apple key-pop measured from Rabee's reference photo:
        // bubble = 1.90x key width, 1.58x key height; with Apple
        // key 33.5x43pt that is ~64x68pt absolute, detached with
        // its bottom ~6pt above the pressed key (key stays visible
        // underneath). Fixed size regardless of HAMS key size.
        let w: CGFloat = 64, h: CGFloat = 68
        let frame = CGRect(x: min(max(2, f.midX - w / 2), view.bounds.width - w - 2),
                           y: max(2, f.minY - h - 6), width: w, height: h)
        charPreview.frame = frame
        charPreviewShadow.frame = frame
        charPreviewShadow.layer.shadowPath =
            UIBezierPath(roundedRect: charPreviewShadow.bounds,
                         cornerRadius: 14).cgPath
        charPreviewShadow.isHidden = false
        charPreview.isHidden = false
        view.bringSubviewToFront(charPreviewShadow)
        view.bringSubviewToFront(charPreview)
    }
    @objc private func keyPreviewDown(_ sender: UIButton) {
        charPreview.isUserInteractionEnabled = false
        showCharPreview(for: sender)
    }
    @objc private func keyPreviewUp() { charPreview.isHidden = true; charPreviewShadow.isHidden = true }


    private static let alternatesMap: [String: [String]] = [
        "ا": ["ا","أ","إ","آ","ى"], "ي": ["ي","ئ","ى"], "ى": ["ى","ي","ئ"],
        "و": ["و","ؤ"], "ء": ["ء","ئ","ؤ"], "ة": ["ة","ه"], "ه": ["ه","ة"],
        "ل": ["ل","لا","لأ","لإ","لآ"],
        // Arabic keys with no true Arabic alternate (ص ض ط ظ ع غ ف ق
        // ج ح خ د ذ ر ز س ش ب ت ث ك ن م) intentionally have NO entry:
        // long-press shows nothing. Urdu/Persian/Pashto variants
        // (ڝ چ ژ ڭ…) were removed at Rabee's request 2027-01-02 —
        // only letters of the Arabic language belong here.
        "٠": ["٠","0"], "١": ["١","1"], "٢": ["٢","2"],
        "٣": ["٣","3"], "٤": ["٤","4"], "٥": ["٥","5"], "٦": ["٦","6"],
        "٧": ["٧","7"], "٨": ["٨","8"], "٩": ["٩","9"],
        "a": ["a","à","á","â","ä","æ","ã","å","ā"], "A": ["A","À","Á","Â","Ä","Æ","Ã","Å","Ā"],
        "c": ["c","ç","ć","č"], "C": ["C","Ç","Ć","Č"],
        "e": ["e","è","é","ê","ë","ē","ė","ę"], "E": ["E","È","É","Ê","Ë","Ē","Ė","Ę"],
        "i": ["i","ì","í","î","ï","ī","į"], "I": ["I","Ì","Í","Î","Ï","Ī","Į"],
        "l": ["l","ł"], "L": ["L","Ł"], "n": ["n","ñ","ń"], "N": ["N","Ñ","Ń"],
        "o": ["o","ò","ó","ô","ö","õ","ø","ō","œ"], "O": ["O","Ò","Ó","Ô","Ö","Õ","Ø","Ō","Œ"],
        "s": ["s","ß","ś","š"], "S": ["S","Ś","Š"],
        "u": ["u","ù","ú","û","ü","ū","ů"], "U": ["U","Ù","Ú","Û","Ü","Ū","Ů"],
        "y": ["y","ÿ","ý"], "Y": ["Y","Ÿ","Ý"], "z": ["z","ź","ż","ž"], "Z": ["Z","Ź","Ż","Ž"],
        ".": [".","…","。"], ",": [",","،","؛"], "?": ["?","؟","¿"], "!": ["!","¡"],
        "-": ["-","–","—","•"], "/": ["/","\\"], ":": [":","؛"], ";": [";","؛"],
        "(": ["(","[" ,"{"], ")": [")","]","}"], "$": ["$","€","£","¥","₹","₽"],
        "&": ["&","§"], "@": ["@","©"], "\"": ["\"","“","”","«","»"], "'": ["'","‘","’","‚"],
        "0": ["0","٠","°"], "1": ["1","١","¹","½"], "2": ["2","٢","²"], "3": ["3","٣","³"],
        "4": ["4","٤"], "5": ["5","٥"], "6": ["6","٦"], "7": ["7","٧"],
        "8": ["8","٨"], "9": ["9","٩"],
    ]
    private static let diacritics = ["َ","ً","ُ","ٌ","ِ","ٍ","ّ","ْ","ٰ","ـ"]

    private func attachLongPress(_ key: UIButton) {
        let g = UILongPressGestureRecognizer(target: self, action: #selector(keyLongPressed(_:)))
        g.minimumPressDuration = 0.35
        g.cancelsTouchesInView = false
        key.addGestureRecognizer(g)
    }

    private func showAlternates(_ values: [String], above key: UIButton, selected: Int) {
        alternateValues = values
        alternateSelected = selected
        alternatesPopup.subviews.forEach { $0.removeFromSuperview() }
        alternateLabels = values.map { v in
            let l = UILabel()
            l.text = v
            l.textAlignment = .center
            l.font = .systemFont(ofSize: 22, weight: .regular)
            l.textColor = .label
            l.layer.cornerRadius = 8
            l.clipsToBounds = true
            alternatesPopup.addSubview(l)
            return l
        }
        let cellW: CGFloat = 40, h: CGFloat = 50
        let w = min(view.bounds.width - 8, cellW * CGFloat(values.count))
        let f = key.convert(key.bounds, to: view)
        alternatesPopup.frame = CGRect(
            x: min(max(4, f.midX - w / 2), view.bounds.width - w - 4),
            y: max(4, f.minY - h - 8), width: w, height: h)
        alternatesPopup.backgroundColor = Self.keyColor
        alternatesPopup.layer.cornerRadius = 14
        alternatesPopup.layer.cornerCurve = .continuous
        alternatesPopup.layer.shadowColor = UIColor.black.cgColor
        alternatesPopup.layer.shadowOpacity = 0.3
        alternatesPopup.layer.shadowOffset = CGSize(width: 0, height: 2)
        alternatesPopup.layer.shadowRadius = 5
        alternatesPopup.isUserInteractionEnabled = false
        let cw = w / CGFloat(values.count)
        for (i, l) in alternateLabels.enumerated() {
            l.frame = CGRect(x: cw * CGFloat(i), y: 2, width: cw, height: h - 4)
        }
        if alternatesPopup.superview == nil { view.addSubview(alternatesPopup) }
        alternatesPopup.isHidden = false
        view.bringSubviewToFront(alternatesPopup)
        highlightAlternate()
    }

    private func highlightAlternate() {
        for (i, l) in alternateLabels.enumerated() {
            l.backgroundColor = i == alternateSelected
                ? UIColor.systemBlue : .clear
            l.textColor = i == alternateSelected ? .white : .label
        }
    }

    @objc private func keyLongPressed(_ g: UILongPressGestureRecognizer) {
        guard let key = g.view as? UIButton,
              let base = key.accessibilityLabel else { return }
        switch g.state {
        case .began:
            let values = Self.alternatesMap[base] ?? []
            guard values.count > 1 else { return }
            // Base letter is NOT inserted yet (insert-on-release);
            // suppress its commit while alternates are showing.
            pendingKeyTouches.last(where: { $0.origin === key })?
                .alternatesActive = true
            longPressBase = base
            charPreview.isHidden = true
            charPreviewShadow.isHidden = true
            popupHaptic.prepare()
            popupHaptic.impactOccurred(intensity: 0.7)
            showAlternates(values, above: key, selected: 0)
        case .changed:
            guard longPressBase != nil, !alternateLabels.isEmpty else { return }
            let x = g.location(in: alternatesPopup).x
            let cw = alternatesPopup.bounds.width / CGFloat(alternateLabels.count)
            alternateSelected = min(max(0, Int(x / cw)), alternateLabels.count - 1)
            highlightAlternate()
        case .ended:
            guard longPressBase != nil else { return }
            let chosen = alternateValues[alternateSelected]
            // Base was never inserted (insert-on-release, suppressed
            // while alternates showed): insert the chosen alternate.
            textDocumentProxy.insertText(chosen)
            if let pending = pendingKeyTouches.last(where: {
                $0.origin === key
            }) { pending.committed = true }
            longPressBase = nil
            alternatesPopup.isHidden = true
        case .cancelled, .failed:
            longPressBase = nil
            alternatesPopup.isHidden = true
        default: break
        }
    }

    /// Diacritics/tanwin button (Apple-style): tap shows the marks,
    /// tap a mark to insert it; tap elsewhere dismisses.
    @objc private func diacriticsTapped(_ sender: UIButton) {
        if !alternatesPopup.isHidden, longPressBase == "diacritics" {
            alternatesPopup.isHidden = true
            longPressBase = nil
            return
        }
        longPressBase = "diacritics"
        alternateValues = Self.diacritics
        popupHaptic.prepare()
        popupHaptic.impactOccurred(intensity: 0.6)
        showAlternates(Self.diacritics, above: sender, selected: -1)
        alternatesPopup.isUserInteractionEnabled = true
        for (i, l) in alternateLabels.enumerated() {
            l.isUserInteractionEnabled = true
            let tap = UITapGestureRecognizer(target: self, action: #selector(diacriticChosen(_:)))
            l.addGestureRecognizer(tap)
            l.tag = i
        }
    }
    @objc private func diacriticChosen(_ g: UITapGestureRecognizer) {
        guard let l = g.view, alternateValues.indices.contains(l.tag) else { return }
        if longPressBase == "emojiTone" {
            insertEmoji(alternateValues[l.tag])
        } else {
            textDocumentProxy.insertText(alternateValues[l.tag])
        }
        alternatesPopup.isHidden = true
        longPressBase = nil
    }

    private func letterKeys(_ letters: [String]) -> [UIButton] {
        letters.map { letter in
            let shown = (shiftOn || capsLock) ? letter.uppercased() : letter
            let isArabic = shown.unicodeScalars.first.map {
                (0x0600...0x06FF).contains($0.value) } ?? false
            let key = makeKey(shown, fontSize: isArabic ? 23 : 22)
            key.accessibilityLabel = shown
            attachCharacterTouch(key)
            attachLongPress(key)
            return key
        }
    }

    private func plainKeys(_ titles: [String]) -> [UIButton] {
        titles.map { title in
            let key = makeKey(title)
            key.accessibilityLabel = title
            attachCharacterTouch(key)
            attachLongPress(key)
            return key
        }
    }

    private func deleteKey() -> UIButton {
        let key = makeKey("⌫", function: true, fontSize: 20)
        key.accessibilityLabel = "delete"
        key.addTarget(self, action: #selector(deleteDown), for: .touchDown)
        key.addTarget(self, action: #selector(deleteUp),
                      for: [.touchUpInside, .touchUpOutside, .touchCancel])
        return key
    }

    private func functionKey(_ title: String, fontSize: CGFloat = 16,
                             action: Selector) -> UIButton {
        let key = makeKey(title, function: true, fontSize: fontSize)
        key.addTarget(self, action: action, for: .touchUpInside)
        return key
    }

    /// Apple-style diacritics key icon: dotted circle with tanwin
    /// fatha (two short strokes) above it, drawn as a template
    /// image so it follows light/dark label colour.
    /// Apple emoji-button face, custom-drawn to Rabee's photo
    /// (2027-01-02): solid filled circle, two small oval dot eyes,
    /// wide open smiling half-moon mouth. Template image tinted
    /// .label (white in dark mode); eyes/mouth are cut out so the
    /// function-key colour shows through, light and dark alike.
    private static func emojiFaceIcon() -> UIImage {
        let size = CGSize(width: 23, height: 23)
        let img = UIGraphicsImageRenderer(size: size).image { ctx in
            let c = ctx.cgContext
            c.setFillColor(UIColor.black.cgColor)
            c.fillEllipse(in: CGRect(x: 0.5, y: 0.5, width: 22, height: 22))
            c.setBlendMode(.clear)
            // Eyes: small vertical ovals.
            c.fillEllipse(in: CGRect(x: 6.6, y: 7.4, width: 2.6, height: 3.4))
            c.fillEllipse(in: CGRect(x: 13.8, y: 7.4, width: 2.6, height: 3.4))
            // Mouth: wide open half-moon smile, slight upper curve.
            let mouth = UIBezierPath()
            mouth.move(to: CGPoint(x: 5.2, y: 13.2))
            mouth.addQuadCurve(to: CGPoint(x: 17.8, y: 13.2),
                               controlPoint: CGPoint(x: 11.5, y: 15.0))
            mouth.addArc(withCenter: CGPoint(x: 11.5, y: 13.2),
                         radius: 6.3, startAngle: 0,
                         endAngle: .pi, clockwise: true)
            mouth.close()
            mouth.fill()
        }
        return img.withRenderingMode(.alwaysTemplate)
    }

    private static func diacriticsIcon() -> UIImage {
        // Softened to Rabee's Apple close-up (2027-01-02): many tiny
        // fine round dots, delicate parallel tanwin strokes with
        // round caps, clear gap, compact and centred.
        let size = CGSize(width: 30, height: 30)
        let img = UIGraphicsImageRenderer(size: size).image { ctx in
            let c = ctx.cgContext
            c.setStrokeColor(UIColor.black.cgColor)
            c.setFillColor(UIColor.black.cgColor)
            c.setLineCap(.round)
            // Tanwin fatha: two short parallel strokes, slightly
            // slanted up to the right, modest length.
            c.setLineWidth(1.5)
            for dy in [CGFloat(0), CGFloat(3.4)] {
                c.move(to: CGPoint(x: 12.2, y: 8.6 + dy))
                c.addLine(to: CGPoint(x: 17.8, y: 7.1 + dy))
            }
            c.strokePath()
            // Dotted circle lower-centre: 18 tiny individual round
            // dots (not dashes), evenly spaced.
            let centre = CGPoint(x: 15, y: 21.5)
            let radius: CGFloat = 5.6
            let dot: CGFloat = 1.15
            for i in 0..<18 {
                let a = CGFloat(i) / 18 * 2 * .pi
                let p = CGPoint(x: centre.x + radius * cos(a),
                                y: centre.y + radius * sin(a))
                c.fillEllipse(in: CGRect(x: p.x - dot / 2, y: p.y - dot / 2,
                                         width: dot, height: dot))
            }
        }
        return img.withRenderingMode(.alwaysTemplate)
    }

    /// Any keyboard use counts as session activity (throttled):
    /// renews the app idle deadline so dictation stays ready
    /// while Rabee is actually typing, not only after dictation.
    private func noteKeyboardActivity() {
        guard channel.isConnected,
              Date().timeIntervalSince(lastActivitySent) > 60 else { return }
        lastActivitySent = Date()
        channel.send(ChannelMessage(type: "activity", command: "typing"))
    }

    /// Bottom row: page/language switch, bigger space (no globe —
    /// iOS provides its own below the keyboard, Rabee),
    /// space branded HAMS in grey, return — Apple proportions.
    private func bottomRow(leftTitle: String, leftAction: Selector,
                           languageTitle: String?,
                           diacritics: Bool = false) -> UIStackView {
        let left = functionKey(leftTitle, action: leftAction)
        let space = makeSpaceKey()
        space.addTarget(self, action: #selector(spaceTapped), for: .touchDown)
        let ret = functionKey("return", action: #selector(returnTapped))
        if diacritics {
            // Apple Arabic bottom row: return-arrow icon, wide key.
            ret.setTitle(nil, for: .normal)
            ret.setImage(UIImage(systemName: "return",
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 20, weight: .regular)), for: .normal)
            ret.tintColor = .label
            ret.accessibilityLabel = "return"
        }
        var keys: [UIButton] = [left]
        if let languageTitle = languageTitle {
            keys.append(functionKey(languageTitle, action: #selector(languageTapped)))
        }
        // Emoji button in its Apple place; opens HAMS' own emoji
        // panel (never switches to Apple's keyboard).
        let emoji = makeKey("", function: true, fontSize: 20)
        emoji.setImage(Self.emojiFaceIcon(), for: .normal)
        emoji.tintColor = .label
        emoji.accessibilityLabel = "emoji"
        emoji.addTarget(self, action: #selector(emojiTapped), for: .touchUpInside)
        emoji.widthAnchor.constraint(equalToConstant: 44).isActive = true
        keys.append(emoji)
        keys.append(space)
        if diacritics {
            // Right side, immediately left of return (Rabee
            // 2027-01-01), with Apple's dotted-circle + tanwin
            // fatha icon so it does not look empty. No emoji key:
            // it only jumped to Apple's keyboard.
            let d = makeKey("", function: true, fontSize: 22)
            d.setImage(Self.diacriticsIcon(), for: .normal)
            d.tintColor = .label
            d.accessibilityLabel = "diacritics"
            d.addTarget(self, action: #selector(diacriticsTapped(_:)), for: .touchUpInside)
            d.widthAnchor.constraint(equalToConstant: 44).isActive = true
            keys.append(d)
        }
        keys.append(ret)
        let row = KeyStackView(arrangedSubviews: keys)
        row.axis = .horizontal
        row.spacing = 6
        row.semanticContentAttribute = .forceLeftToRight
        // Space absorbs all flexible width; every other bottom
        // key is fixed-width (emoji back in its slot, space normal).
        space.setContentHuggingPriority(.defaultLow, for: .horizontal)
        space.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        left.widthAnchor.constraint(equalToConstant: 52).isActive = true
        if languageTitle != nil {
            keys[1].widthAnchor.constraint(equalToConstant: 44).isActive = true
        }
        ret.widthAnchor.constraint(equalToConstant: 72).isActive = true
        return row
    }

    /// Permanent full numbers row above the letters (Rabee
    /// 2027-01-01: 'مش زر واحد، صف الأرقام كامل حطه فوق').
    /// Slightly shorter than letter rows; long-press a digit for
    /// the other numeral system.
    private func numberRow(arabic: Bool) -> UIStackView {
        let digits = arabic
            ? ["١","٢","٣","٤","٥","٦","٧","٨","٩","٠"]
            : ["1","2","3","4","5","6","7","8","9","0"]
        let keys = digits.map { d -> UIButton in
            let key = makeKey(d, fontSize: 20)
            key.accessibilityLabel = d
            attachCharacterTouch(key)
            attachLongPress(key)
            // Shorter than letter rows: replace makeKey's height.
            for c in key.constraints where c.firstAttribute == .height {
                c.constant = 43 + heightDelta / 5
            }
            return key
        }
        return keyRow(keys)
    }

    private func rebuildKeys() {
        for sub in keysContainer.arrangedSubviews {
            keysContainer.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        switch keyPage {
        case .arabic:
            keysContainer.addArrangedSubview(numberRow(arabic: true))
            // Apple Arabic RTL visual order (Rabee screenshot):
            // ض ص ث ق ف غ ع ه خ ح ج / ش س ي ب ل ا ت ن م ك ة /
            // ء ظ ط ذ د ز ر و ى + wide delete with clear gap.
            keysContainer.addArrangedSubview(keyRow(letterKeys(
                ["ض","ص","ث","ق","ف","غ","ع","ه","خ","ح","ج"])))
            keysContainer.addArrangedSubview(keyRow(letterKeys(
                ["ش","س","ي","ب","ل","ا","ت","ن","م","ك","ة"])))
            let spacer = UIView()
            spacer.widthAnchor.constraint(equalToConstant: 14).isActive = true
            let delete = deleteKey()
            var row3: [UIButton] = [delete]
            let letters3 = letterKeys(["ء","ظ","ط","ذ","د","ز","ر","و","ى"])
            row3 += letters3
            let row = KeyStackView(arrangedSubviews: letters3 + [spacer, delete])
            row.axis = .horizontal
            row.spacing = 6
            row.distribution = .fill
            row.semanticContentAttribute = .forceLeftToRight
            for key in letters3 {
                key.widthAnchor.constraint(equalTo: letters3[0].widthAnchor).isActive = true
            }
            delete.widthAnchor.constraint(equalTo: letters3[0].widthAnchor,
                                           multiplier: 1.7).isActive = true
            keysContainer.addArrangedSubview(row)
            keysContainer.addArrangedSubview(bottomRow(
                leftTitle: "١٢٣", leftAction: #selector(numbersTapped),
                languageTitle: "EN", diacritics: true))
        case .english:
            keysContainer.addArrangedSubview(numberRow(arabic: false))
            keysContainer.addArrangedSubview(keyRow(letterKeys(
                ["q","w","e","r","t","y","u","i","o","p"])))
            keysContainer.addArrangedSubview(keyRow(letterKeys(
                ["a","s","d","f","g","h","j","k","l"]), insets: (10, 10)))
            let shiftTitle = capsLock ? "⇪" : (shiftOn ? "⬆" : "⇧")
            let shift = functionKey(shiftTitle, fontSize: 20,
                                    action: #selector(shiftTapped))
            if shiftOn || capsLock { shift.backgroundColor = Self.keyColor }
            var row3: [UIButton] = [shift]
            row3 += letterKeys(["z","x","c","v","b","n","m"])
            row3.append(deleteKey())
            let row = keyRow(row3)
            row.distribution = .fill
            for key in row3.dropFirst().dropLast() {
                key.widthAnchor.constraint(equalTo: row3[1].widthAnchor).isActive = true
            }
            shift.widthAnchor.constraint(equalTo: row3[1].widthAnchor, multiplier: 1.4).isActive = true
            row3.last?.widthAnchor.constraint(equalTo: row3[1].widthAnchor, multiplier: 1.4).isActive = true
            keysContainer.addArrangedSubview(row)
            keysContainer.addArrangedSubview(bottomRow(
                leftTitle: "123", leftAction: #selector(numbersTapped),
                languageTitle: "عربي"))
        case .numbers:
            // Arabic page when coming from Arabic letters (Rabee
            // 2027-01-01): Arabic-Indic numerals + ؟ ، ؛ ٪.
            // English page unchanged (Wispr screenshot layout).
            let ar = lastLetterPage == .arabic
            keysContainer.addArrangedSubview(keyRow(plainKeys(ar
                ? ["١","٢","٣","٤","٥","٦","٧","٨","٩","٠"]
                : ["1","2","3","4","5","6","7","8","9","0"])))
            keysContainer.addArrangedSubview(keyRow(plainKeys(ar
                ? ["-","/",":","؛","(",")","٪","&","@","\""]
                : ["-","/",":",";","(",")","$","&","@","\""])))
            var row3: [UIButton] = [functionKey("#+=", action: #selector(symbolsTapped))]
            row3 += plainKeys(ar ? [".","،","؟","!","'"] : [".",",","?","!","'"])
            row3.append(deleteKey())
            let row = keyRow(row3)
            row.distribution = .fill
            for key in row3.dropFirst().dropLast() {
                key.widthAnchor.constraint(equalTo: row3[1].widthAnchor).isActive = true
            }
            row3.first?.widthAnchor.constraint(equalTo: row3[1].widthAnchor, multiplier: 1.5).isActive = true
            row3.last?.widthAnchor.constraint(equalTo: row3[1].widthAnchor, multiplier: 1.5).isActive = true
            keysContainer.addArrangedSubview(row)
            keysContainer.addArrangedSubview(bottomRow(
                leftTitle: ar ? "أبجد" : "ABC",
                leftAction: #selector(lettersTapped),
                languageTitle: nil, diacritics: ar))
        case .symbols:
            let ar = lastLetterPage == .arabic
            keysContainer.addArrangedSubview(keyRow(plainKeys(ar
                ? ["[","]","{","}","#","٪","^","*","+","="]
                : ["[","]","{","}","#","%","^","*","+","="])))
            keysContainer.addArrangedSubview(keyRow(plainKeys(
                ["_","\\","|","~","<",">","€","£","¥","•"])))
            var row3: [UIButton] = [functionKey(ar ? "١٢٣" : "123",
                                                action: #selector(numbersTapped))]
            row3 += plainKeys(ar ? [".","،","؟","!","'"] : [".",",","?","!","'"])
            row3.append(deleteKey())
            let row = keyRow(row3)
            row.distribution = .fill
            for key in row3.dropFirst().dropLast() {
                key.widthAnchor.constraint(equalTo: row3[1].widthAnchor).isActive = true
            }
            row3.first?.widthAnchor.constraint(equalTo: row3[1].widthAnchor, multiplier: 1.5).isActive = true
            row3.last?.widthAnchor.constraint(equalTo: row3[1].widthAnchor, multiplier: 1.5).isActive = true
            keysContainer.addArrangedSubview(row)
            keysContainer.addArrangedSubview(bottomRow(
                leftTitle: ar ? "أبجد" : "ABC",
                leftAction: #selector(lettersTapped),
                languageTitle: nil, diacritics: ar))
        case .emoji:
            keysContainer.addArrangedSubview(makeEmojiPanel())
        }
        updatePanelHeight(animated: false, recording: effectiveState == .recording)
    }

    // MARK: - Emoji panel

    private func makeEmojiPanel() -> UIView {
        let container = UIStackView()
        container.axis = .vertical
        container.spacing = 8
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        layout.itemSize = CGSize(width: 46, height: 46)
        layout.minimumInteritemSpacing = 2
        layout.minimumLineSpacing = 2
        layout.sectionInset = UIEdgeInsets(top: 4, left: 6, bottom: 8, right: 6)
        let cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .clear
        cv.dataSource = self
        cv.delegate = self
        cv.register(EmojiCell.self, forCellWithReuseIdentifier: "emoji")
        cv.heightAnchor.constraint(equalToConstant: 220 + heightDelta).isActive = true
        let lp = UILongPressGestureRecognizer(target: self,
            action: #selector(emojiLongPressed(_:)))
        lp.minimumPressDuration = 0.4
        cv.addGestureRecognizer(lp)
        emojiCollection = cv
        container.addArrangedSubview(cv)
        // Tab bar: ABC back to letters, category icons, backspace.
        let bar = KeyStackView()
        bar.axis = .horizontal
        bar.spacing = 4
        bar.semanticContentAttribute = .forceLeftToRight
        let abc = functionKey(lastLetterPage == .arabic ? "أبجد" : "ABC",
                              action: #selector(lettersTapped))
        abc.widthAnchor.constraint(equalToConstant: 54).isActive = true
        bar.addArrangedSubview(abc)
        for (i, cat) in Self.emojiCategories.enumerated() {
            let b = makeKey(cat.icon, function: true, fontSize: 19)
            b.tag = i
            b.accessibilityLabel = "emoji category \(i)"
            b.addTarget(self, action: #selector(emojiCategoryTapped(_:)),
                        for: .touchUpInside)
            bar.addArrangedSubview(b)
        }
        let del = deleteKey()
        del.widthAnchor.constraint(equalToConstant: 54).isActive = true
        bar.addArrangedSubview(del)
        container.addArrangedSubview(bar)
        return container
    }

    @objc private func emojiTapped() {
        playModifierClick()
        noteKeyboardActivity()
        if keyPage == .arabic || keyPage == .english { lastLetterPage = keyPage }
        keyPage = .emoji
        rebuildKeys()
    }
    @objc private func emojiCategoryTapped(_ sender: UIButton) {
        guard let cv = emojiCollection else { return }
        let section = sender.tag
        if emojiItems(section: section).isEmpty {
            cv.setContentOffset(.zero, animated: true)
        } else {
            cv.scrollToItem(at: IndexPath(item: 0, section: section),
                            at: .top, animated: true)
        }
    }
    private func insertEmoji(_ emoji: String) {
        playKeyClick()
        textDocumentProxy.insertText(emoji)
        var recents = recentEmoji
        recents.removeAll { $0 == emoji }
        recents.insert(emoji, at: 0)
        recentEmoji = recents
    }
    @objc private func emojiLongPressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let cv = emojiCollection,
              let ip = cv.indexPathForItem(at: g.location(in: cv)),
              let cell = cv.cellForItem(at: ip) else { return }
        let base = emojiItems(section: ip.section)[ip.item]
        // Skin-tone variants for people/hands emoji.
        let toneable = base.unicodeScalars.first.map {
            (0x1F440...0x1F64F).contains(Int($0.value))
            || (0x1F900...0x1F9FF).contains(Int($0.value))
        } ?? false
        guard toneable, base.unicodeScalars.count == 1 else { return }
        let tones = ["🏻","🏼","🏽","🏾","🏿"].map { base + $0 }
        longPressBase = "emojiTone"
        alternateValues = [base] + tones
        popupHaptic.prepare()
        popupHaptic.impactOccurred(intensity: 0.6)
        // Anchor popup above the cell (convert via a temp button frame).
        let anchor = UIButton()
        anchor.frame = cell.convert(cell.bounds, to: view)
        view.addSubview(anchor)
        showAlternates(alternateValues, above: anchor, selected: 0)
        anchor.removeFromSuperview()
        alternatesPopup.isUserInteractionEnabled = true
        for (i, l) in alternateLabels.enumerated() {
            l.isUserInteractionEnabled = true
            l.tag = i
            l.addGestureRecognizer(UITapGestureRecognizer(
                target: self, action: #selector(diacriticChosen(_:))))
        }
    }

    func numberOfSections(in collectionView: UICollectionView) -> Int {
        Self.emojiCategories.count
    }
    func collectionView(_ collectionView: UICollectionView,
                        numberOfItemsInSection section: Int) -> Int {
        emojiItems(section: section).count
    }
    func collectionView(_ collectionView: UICollectionView,
                        cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: "emoji", for: indexPath) as! EmojiCell
        cell.label.text = emojiItems(section: indexPath.section)[indexPath.item]
        return cell
    }
    func collectionView(_ collectionView: UICollectionView,
                        didSelectItemAt indexPath: IndexPath) {
        insertEmoji(emojiItems(section: indexPath.section)[indexPath.item])
    }

    // MARK: - Key actions

    /// Apple-style character touch (Rabee 2027-01-02): preview on
    /// touch-down, slide to correct the candidate letter, insert on
    /// release. Rollover: a new touch-down commits earlier pending
    /// touches first, so fast two-thumb typing keeps down-order and
    /// never drops or swaps letters.
    private func attachCharacterTouch(_ key: UIButton) {
        guard let key = key as? ExpandedKeyButton else { return }
        key.onTouchDown = { [weak self] origin, _ in
            guard let self else { return }
            // Commit earlier pending touches (rollover), except one
            // showing long-press alternates.
            for pending in self.pendingKeyTouches
            where !pending.committed && !pending.alternatesActive {
                self.commitKeyTouch(pending)
            }
            self.pendingKeyTouches.removeAll { $0.committed }
            let pending = PendingKeyTouch(origin: origin)
            self.pendingKeyTouches.append(pending)
            self.playKeyClick()
            self.noteKeyboardActivity()
            self.showCharPreview(for: origin)
        }
        key.onTouchMove = { [weak self] origin, point in
            guard let self,
                  let pending = self.pendingKeyTouches.last(where: {
                      $0.origin === origin && !$0.committed
                  }), !pending.alternatesActive else { return }
            let inView = origin.convert(point, to: self.view)
            if let nearest = self.nearestCharacterKey(to: inView),
               nearest !== pending.candidate {
                pending.candidate = nearest
                self.showCharPreview(for: nearest)
            }
        }
        key.onTouchUp = { [weak self] origin, _ in
            guard let self else { return }
            self.keyPreviewUp()
            guard let pending = self.pendingKeyTouches.last(where: {
                $0.origin === origin
            }) else { return }
            if !pending.committed && !pending.alternatesActive {
                self.commitKeyTouch(pending)
            }
            self.pendingKeyTouches.removeAll { $0 === pending }
        }
        key.onTouchCancel = { [weak self] origin in
            guard let self else { return }
            self.keyPreviewUp()
            self.pendingKeyTouches.removeAll { $0.origin === origin }
        }
    }

    private func commitKeyTouch(_ pending: PendingKeyTouch) {
        pending.committed = true
        guard let text = pending.candidate.accessibilityLabel,
              !text.isEmpty else { return }
        textDocumentProxy.insertText(text)
        lastInsertedCharacter = text
        if keyPage == .english, shiftOn, !capsLock {
            shiftOn = false
            rebuildKeys()
        }
    }

    /// Last character we inserted, for adaptive hit resolution when
    /// the host gives no document context.
    private var lastInsertedCharacter: String?

    /// Lightweight Arabic adaptive hit regions (Rabee authorised
    /// matching Apple standards 2027-01-02). Apple's accuracy is
    /// largely invisible tap areas that resize by next-letter
    /// probability. This is a tiny deterministic approximation:
    /// border/gap taps resolve by centre distance minus a bonus
    /// from Arabic bigram likelihood after the previous letter.
    /// A clear tap near a key centre ALWAYS wins outright, visible
    /// keys never change, and text is never autocorrected — only
    /// which key a borderline touch belongs to. No network.
    /// Likely-next letters per previous letter, most likely first.
    private static let arabicNextLetters: [String: String] = [
        "ا": "لنمرتيبسعقهدوفكحخجشصضطظغزذثة",
        "ل": "ايمهنتبعقرسوفكحدجخشصضطظغزذث",
        "م": "نايتعرسهوبقلدفحكجخشصضطظغزذث",
        "ن": "تايهمسعقربولدفحكجخشصضطظغزذث",
        "ت": "ياعرمنهسقبولدفحكجخشصضطظغزذث",
        "ي": "نماتعرسهوبلقدفحكجخشصضطظغزذث",
        "ر": "ياتمنعسهوبقلدفحكجخشصضطظغزذث",
        "ب": "ايعرتمنسهولقدفحكجخشصضطظغزذث",
        "ع": "ليارنمتسهوبقدفحكجخشصضطظغزذث",
        "س": "تياعمنرهوبقلدفحكجخشصضطظغزذث",
        "ه": "ايمنترسعوبلقدفحكجخشصضطظغزذث",
        "و": "نرايتمسعهبلقدفحكجخشصضطظغزذث",
        "ق": "ايترمنسعهوبلدفحكجخشصضطظغزذث",
        "ف": "ياترمنسعهوبلقدحكجخشصضطظغزذث",
        "د": "يارتمنسهوبلقدفحكجخشصضطظغزذث",
        "ح": "ياترمنسهوبلقدفكجخشصضطظغزذث",
        "خ": "ياترمنسهوبلقدفحكجشصضطظغزذث",
        "ج": "ياترمنسهوبلقدفحكخشصضطظغزذث",
        "ش": "ياترمنسهوبلقدفحكجخصضطظغزذث",
        "ك": "ياترمنسهوبلقدفحجخشصضطظغزذث",
        "ص": "ياترمنسهوبلقدفحكجخشضطظغزذث",
        "ض": "يارتمنهوبلقدفحكجخشصطظغزذث",
        "ط": "يارتمنهوبلقدفحكجخشصضظغزذث",
        "ظ": "يارتمنهوبلقدفحكجخشصضطغزذث",
        "غ": "يارتمنهوبلقدفحكجخشصضطظزذث",
        "ز": "يارتمنهوبلقدفحكجخشصضطظغذث",
        "ذ": "يارتمنهوبلقدفحكجخشصضطظغزث",
        "ث": "يارتمنهوبلقدفحكجخشصضطظغزذ",
        "ة": "ايمنترسعهوبلقدفحكجخشصضطظغزذث",
        "ء": "ايمنترسعهوبلقدفحكجخشصضطظغزذث",
        "ى": "نمنترسعهوبلقدفحكجخشصضطظغزذث",
        "ؤ": "نمنترسعهوبلقدفحكجخشصضطظغزذث",
        "ئ": "نمنترسعهوبلقدفحكجخشصضطظغزذث",
        "أ": "نلمرتيبسعقهدوفكحخجشصضطظغزذثة",
        "إ": "نلمرتيبسعقهدوفكحخجشصضطظغزذثة",
        "آ": "نلمرتيبسعقهدوفكحخجشصضطظغزذثة",
    ]
    /// Fallback letter frequency when there is no previous letter.
    private static let arabicFrequencyOrder =
        "المنتيربعسهوقفحكدجشخصضطزذثغظةىءؤئ"

    private func arabicHitBonus(for letter: String) -> CGFloat {
        let context = textDocumentProxy.documentContextBeforeInput
        var previous: String?
        if let last = context?.last, last.isLetter {
            previous = String(last)
        } else if context == nil || context!.isEmpty {
            previous = lastInsertedCharacter
        }
        let order: String
        if let previous, let next = Self.arabicNextLetters[previous] {
            order = next
        } else {
            order = Self.arabicFrequencyOrder
        }
        guard letter.count == 1,
              let idx = order.firstIndex(of: Character(letter)) else {
            return 0
        }
        let rank = order.distance(from: order.startIndex, to: idx)
        // Most likely next letter: ~7pt effective expansion into
        // the gap/neighbour border; decays with rank. Never enough
        // to steal a clear centre tap (handled before scoring).
        return CGFloat(7.0 / (1.0 + Double(rank) * 0.35))
    }

    /// Character key for a point: clear centre tap wins outright;
    /// border/gap taps resolve by nearest centre, with Arabic
    /// adaptive bonus. Nil in dead areas (caller keeps candidate).
    private func nearestCharacterKey(to point: CGPoint) -> ExpandedKeyButton? {
        var candidates: [(ExpandedKeyButton, CGRect, CGFloat)] = []
        func scan(_ view: UIView) {
            for sub in view.subviews {
                if let key = sub as? ExpandedKeyButton,
                   key.onTouchDown != nil, !key.isHidden, key.alpha > 0.01 {
                    let frame = key.convert(key.bounds, to: self.view)
                    let expanded = frame.insetBy(dx: -3, dy: -6)
                    if expanded.contains(point) {
                        let d = hypot(frame.midX - point.x,
                                      frame.midY - point.y)
                        candidates.append((key, frame, d))
                    }
                }
                scan(sub)
            }
        }
        scan(keysContainer)
        guard !candidates.isEmpty else { return nil }
        // Clear tap near a centre always wins — probability can
        // never override an unambiguous touch.
        for (key, frame, _) in candidates {
            let centre = frame.insetBy(dx: frame.width * 0.25,
                                       dy: frame.height * 0.25)
            if centre.contains(point) { return key }
        }
        return candidates.min { a, b in
            let aLetter = a.0.accessibilityLabel ?? ""
            let bLetter = b.0.accessibilityLabel ?? ""
            let aScore = a.2 - arabicHitBonus(for: aLetter)
            let bScore = b.2 - arabicHitBonus(for: bLetter)
            return aScore < bScore
        }?.0
    }
    @objc private func spaceTapped() {
        playModifierClick()
        lastInsertedCharacter = nil
        textDocumentProxy.insertText(" ")
    }
    @objc private func returnTapped() { playModifierClick(); textDocumentProxy.insertText("\n") }
    @objc private func slidersTapped() { openMainApp() }
    @objc private func languageTapped() {
        playModifierClick()
        keyPage = (keyPage == .arabic) ? .english : .arabic
        lastLetterPage = keyPage
        rebuildKeys()
    }
    @objc private func numbersTapped() {
        playModifierClick()
        if keyPage == .arabic || keyPage == .english { lastLetterPage = keyPage }
        keyPage = .numbers; rebuildKeys()
    }
    @objc private func symbolsTapped() { playModifierClick(); keyPage = .symbols; rebuildKeys() }
    @objc private func lettersTapped() { playModifierClick(); keyPage = lastLetterPage; rebuildKeys() }
    @objc private func shiftTapped() {
        playModifierClick()
        let now = Date()
        if let last = lastShiftTap, now.timeIntervalSince(last) < 0.35 {
            capsLock = !capsLock
            shiftOn = capsLock
            lastShiftTap = nil
        } else {
            lastShiftTap = now
            if capsLock { capsLock = false; shiftOn = false }
            else { shiftOn = !shiftOn }
        }
        rebuildKeys()
    }
    @objc private func deleteDown() {
        playDeleteClick()
        textDocumentProxy.deleteBackward()
        deleteRepeatTimer?.invalidate()
        deleteRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.deleteRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.09, repeats: true) { [weak self] _ in
                self?.textDocumentProxy.deleteBackward()
            }
        }
    }
    @objc private func deleteUp() {
        deleteRepeatTimer?.invalidate()
        deleteRepeatTimer = nil
    }


    @objc private func micTapped() {
        if webExperimentOn {
            // Mic tap while paused = resume (Rabee's rule).
            if webPaused { resumeWebDictation(); return }
            if webRecording { stopWebDictation(); return }
            if channel.isConnected { startWebDictation(); return }
            // Need the app alive for tinyasr (not armed/holding mic):
            // socket-first, then web capture; never open the app.
            guard !micTapPending else { return }
            micTapPending = true
            channel.connect()
            pollForWebConnection(attemptsLeft: 40)
            return
        }
        if channel.isConnected {
            // Duplicate-install guard: connected to an OLD copy of the
            // app (holding the port) — do not command it; open the
            // current app instead so its listener can take over.
            if let rv = remoteVersion, rv != ownVersion {
                channel.send(ChannelMessage(type: "diag",
                    text: "mic tap: connected app v\(rv) != keyboard v\(ownVersion), opening current app"))
                channel.disconnect()
                openMainApp()
                return
            }
            channel.send(ChannelMessage(type: "diag",
                text: "mic tap: socket connected (app v\(remoteVersion ?? "?")), command in place, no exit"))
            sendMicCommand()
            return
        }
        // Socket-first, ~2.4s with reconnect cycles, before ever
        // opening the app. Leaving the host app is the last resort.
        guard !micTapPending else { return }
        micTapPending = true
        channel.connect()
        pollForConnection(attemptsLeft: 40) // ~6s socket-first, no exit
    }

    private func pollForWebConnection(attemptsLeft: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self = self else { return }
            if self.channel.isConnected {
                self.micTapPending = false
                self.startWebDictation()
            } else if attemptsLeft > 0 {
                if attemptsLeft % 5 == 0 { self.channel.disconnect(); self.channel.connect() }
                self.pollForWebConnection(attemptsLeft: attemptsLeft - 1)
            } else {
                self.micTapPending = false
                self.showStatus("🧪 Open HAMS once (no Activate needed), then retry")
            }
        }
    }

    private func startWebDictation() {
        remotePartial = ""
        webRecording = true
        webPaused = false
        webSawPartial = false
        pendingWebAudio = []
        webChunkSeq = 0; webChunksSent = 0; webChunksAcked = 0
        remoteState = .recording
        channel.send(ChannelMessage(type: "command", command: "webArm"))
        channel.send(ChannelMessage(type: "command", command: "webStart"))
        webCapture.attach(to: view)
        webCapture.start()
        refreshStatus()
        // Watchdog: if no live partial arrives (app was suspended /
        // webStart lost), resend webStart + flush buffered audio and
        // ping for a snapshot instead of silently recording into void.
        webWatchdog?.invalidate()
        var ticks = 0
        webWatchdog = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            guard let self = self, self.webRecording else { timer.invalidate(); return }
            if self.webPaused { return }
            ticks += 1
            // Resend unacked chunks older than 1.5s every tick
            // (app dedups by seq); stronger than only when no partial.
            let stale = self.pendingWebAudio.filter {
                Date().timeIntervalSince($0.at) >= 1.5
            }
            if !stale.isEmpty {
                self.channel.connect()
                if self.channel.isConnected {
                    for entry in stale { self.channel.send(entry.msg) }
                }
            }
            if !self.webSawPartial && ticks >= 2 {
                self.channel.connect()
                self.channel.send(ChannelMessage(type: "command", command: "webArm"))
                self.channel.send(ChannelMessage(type: "command", command: "webStart"))
                self.channel.send(ChannelMessage(type: "command", command: "ping"))
                self.channel.send(ChannelMessage(type: "diag",
                    text: "web watchdog ticks=\(ticks) chunksSent=\(self.webChunksSent) acked=\(self.webChunksAcked) buffered=\(self.pendingWebAudio.count) connected=\(self.channel.isConnected)"))
            }
        }
    }

    /// Resume web dictation after pause: fresh capture tracks,
    /// app keeps retained samples/stream (silence join appended
    /// app-side). Chunk seq continues so dedup never drops speech.
    private func resumeWebDictation() {
        webPaused = false
        remoteState = .recording
        channel.send(ChannelMessage(type: "command", command: "webResume"))
        webCapture.attach(to: view)
        webCapture.start()
        refreshStatus()
    }

    private func stopWebDictation() {
        webRecording = false
        webPaused = false
        webWatchdog?.invalidate(); webWatchdog = nil
        webCapture.stop() // stops JS tracks + destroys webview: dot off now
        remoteState = .transcribing
        // Flush any buffered audio BEFORE webStop, then resend webStop
        // a few times until result arrives (insertResult dedups by id).
        if channel.isConnected, !pendingWebAudio.isEmpty {
            channel.send(ChannelMessage(type: "command", command: "webStart"))
            for entry in pendingWebAudio { channel.send(entry.msg) }
        }
        channel.send(ChannelMessage(type: "diag",
            text: "web stop chunksSent=\(webChunksSent) acked=\(webChunksAcked) buffered=\(pendingWebAudio.count) sawPartial=\(webSawPartial)"))
        channel.send(ChannelMessage(type: "command", command: "webStop"))
        for delay in [1.5, 3.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.remoteState == .transcribing else { return }
                self.channel.connect()
                self.channel.send(ChannelMessage(type: "command", command: "webStop"))
                self.channel.send(ChannelMessage(type: "command", command: "ping"))
            }
        }
        refreshStatus()
    }

    private func pollForConnection(attemptsLeft: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self = self else { return }
            if self.channel.isConnected {
                self.micTapPending = false
                self.sendMicCommand()
            } else if attemptsLeft > 0 {
                if attemptsLeft % 5 == 0 { self.channel.disconnect(); self.channel.connect() }
                self.pollForConnection(attemptsLeft: attemptsLeft - 1)
            } else {
                self.micTapPending = false
                if SharedStore.sessionAlive {
                    self.sendDarwinCommand()
                } else {
                    self.openMainApp()
                }
            }
        }
    }

    private func sendMicCommand() {
        switch remoteState {
        case .paused:
            // Mic tap while paused = resume retained dictation.
            channel.send(ChannelMessage(type: "command", command: "resume"))
            remoteState = .recording
            refreshStatus()
        case .recording:
            channel.send(ChannelMessage(type: "command", command: "stop"))
            remoteState = .transcribing
            statusLabel.text = "Transcribing…"
        case .transcribing:
            statusLabel.text = "One moment…"
        default:
            remotePartial = ""
            channel.send(ChannelMessage(type: "command", command: "start"))
            remoteState = .recording
            refreshStatus()
            // Self-heal a silently swallowed tap: if the app does
            // not confirm recording within 2.5s (stale socket, app
            // suspended/expired), drop the socket, reconnect once,
            // and only then open the app to reactivate.
            startAckPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self = self, self.startAckPending else { return }
                self.startAckPending = false
                self.remoteState = .idle
                self.refreshStatus()
                if self.startRetryCount < 1 {
                    self.startRetryCount += 1
                    self.channel.disconnect()
                    self.channel.connect()
                    guard !self.micTapPending else { return }
                    self.micTapPending = true
                    self.pollForConnection(attemptsLeft: 20)
                } else {
                    self.startRetryCount = 0
                    self.openMainApp()
                }
            }
        }
    }

    private func sendDarwinCommand() {
        switch SharedStore.state {
        case .paused:
            // App treats start-while-paused as resume.
            DarwinNotify.post(DarwinNotify.startRecording)
            remoteState = .recording
            refreshStatus()
        case .recording:
            DarwinNotify.post(DarwinNotify.stopRecording)
            statusLabel.text = "Transcribing…"
        case .transcribing:
            statusLabel.text = "One moment…"
        default:
            DarwinNotify.post(DarwinNotify.startRecording)
            // Same dead-end guard: heartbeat fresh but app not
            // actually responding must not swallow the tap.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self = self else { return }
                if SharedStore.state != .recording,
                   self.remoteState != .recording {
                    self.openMainApp()
                }
            }
        }
    }

    @objc private func cancelTapped() {
        if webRecording {
            webRecording = false
            webPaused = false
            webWatchdog?.invalidate(); webWatchdog = nil
            pendingWebAudio = []
            webCapture.stop()
            channel.send(ChannelMessage(type: "command", command: "webCancel"))
        } else if channel.isConnected {
            channel.send(ChannelMessage(type: "command", command: "cancel"))
        }
        remoteState = .armed
        remotePartial = ""
        previewLabel.text = "Recording cancelled"
        previewLabel.textColor = .secondaryLabel
        previewExpanded = false
        refreshStatus()
        updatePanelHeight(animated: true, recording: false)
    }

    /// recording = mic live; paused = dictation retained, mic off.
    /// Row/box/buttons stay up for both; pulse/rings/timer only run
    /// while actually recording.
    private func updateRecordingRow(recording: Bool, paused: Bool = false) {
        let active = recording || paused
        updatePanelHeight(animated: true, recording: active)
        // Transition block runs on ANY state change (idle/recording/
        // paused), so rings/glow stop on pause and restart on resume,
        // not only when the row appears/disappears.
        let uiState = recording ? "recording" : paused ? "paused" : "idle"
        let visibilityChange = recordingRow.isHidden == active
        if uiState != lastDictationUIState {
            lastDictationUIState = uiState
            setRingsActive(recording)
            // Soft foggy blur/glow inside the glass text box (Telegram),
            // pulsing gently while recording — replaces waveform bars.
            if let box = previewBoxRef {
                box.layer.shadowColor = UIColor.black.cgColor
                box.layer.removeAnimation(forKey: "glow")
                fogView.layer.removeAllAnimations()
                if recording {
                    // Slow build (~1.8s) then gentle breathing pulse,
                    // Telegram-style — not an instant flash.
                    box.layer.shadowRadius = 20
                    let glow = CAKeyframeAnimation(keyPath: "shadowOpacity")
                    glow.values = [0.08, 0.5, 0.28, 0.5]
                    glow.keyTimes = [0, 0.35, 0.65, 1]
                    glow.duration = 5.2
                    glow.repeatCount = .infinity
                    glow.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    box.layer.add(glow, forKey: "glow")
                    UIView.animate(withDuration: 1.8, delay: 0,
                                   options: [.curveEaseInOut, .allowUserInteraction],
                                   animations: { self.fogView.alpha = 0.85 },
                                   completion: { _ in
                                       UIView.animate(withDuration: 2.4, delay: 0,
                                                      options: [.autoreverse, .repeat, .curveEaseInOut, .allowUserInteraction],
                                                      animations: { self.fogView.alpha = 0.45 },
                                                      completion: nil)
                                   })
                } else {
                    box.layer.shadowOpacity = 0.08
                    box.layer.shadowRadius = 8
                    UIView.animate(withDuration: 0.8, delay: 0,
                                   options: [.curveEaseOut, .allowUserInteraction],
                                   animations: { self.fogView.alpha = paused ? 0.25 : 0 },
                                   completion: nil)
                }
            }
            finishButton.isHidden = !active
            dictationPauseButton.isHidden = !active
            if active, visibilityChange {
                finishButton.alpha = 0
                finishButton.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
                UIView.animate(withDuration: 0.45, delay: 0.1,
                               usingSpringWithDamping: 0.65, initialSpringVelocity: 0.8,
                               options: [], animations: {
                                   self.finishButton.alpha = 1
                                   self.finishButton.transform = .identity
                               }, completion: nil)
            }
            if visibilityChange {
                // Smooth spring reveal/hide like Telegram's recording bar.
                recordingRow.alpha = active ? 0 : 1
                recordingRow.transform = CGAffineTransform(translationX: 0, y: active ? 10 : 0)
                recordingRow.isHidden = false
                UIView.animate(withDuration: 0.45, delay: 0,
                               usingSpringWithDamping: 0.8, initialSpringVelocity: 0.6,
                               options: [.curveEaseOut],
                               animations: {
                                   self.recordingRow.alpha = active ? 1 : 0
                                   self.recordingRow.transform = active ? .identity
                                       : CGAffineTransform(translationX: 0, y: 10)
                                   self.view.layoutIfNeeded()
                               },
                               completion: { _ in
                                   if !active { self.recordingRow.isHidden = true }
                               })
            } else if active {
                recordingRow.isHidden = false
                recordingRow.alpha = 1
                recordingRow.transform = .identity
            }
        }
        // Pause stays visible while paused (no layout shift) but
        // dimmed/disabled: resume is the mic button.
        dictationPauseButton.isHidden = !active
        dictationPauseButton.isEnabled = recording
        dictationPauseButton.alpha = paused ? 0.4 : 1
        finishButton.isHidden = !active
        // Mic button gentle pulse while recording (Telegram morph feel).
        if recording {
            UIView.animate(withDuration: 0.55, delay: 0,
                           options: [.autoreverse, .repeat, .allowUserInteraction],
                           animations: {
                               self.micButton.transform = CGAffineTransform(scaleX: 1.08, y: 1.08)
                           },
                           completion: nil)
        } else {
            micButton.layer.removeAllAnimations()
            micButton.transform = .identity
        }
        if paused, let start = recordingStartedAt {
            accumulatedElapsed += Date().timeIntervalSince(start)
            recordingStartedAt = nil
        }
        if active {
            if recording, recordingStartedAt == nil { recordingStartedAt = Date() }
            // «Listening...» in the box until live speech appears.
            if recording, remotePartial.isEmpty,
               previewLabel.text?.isEmpty != false || previewLabel.text == "Listening..." {
                previewLabel.text = "Listening..."
                previewLabel.textColor = .secondaryLabel
            }
            if waveformTimer == nil {
                waveformTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
                    guard let self = self else { return }
                    let isPaused = self.effectiveState == .paused
                    let elapsed = self.accumulatedElapsed
                        + (self.recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0)
                    let sec = Int(elapsed)
                    let hundredths = Int((elapsed - Double(sec)) * 100)
                    self.timerLabel.text = String(
                        format: "%d:%02d,%02d", sec / 60, sec % 60, hundredths)
                    // Blinking red dot while recording; steady grey
                    // while paused (mic off, text retained).
                    self.recordDot.backgroundColor = isPaused ? .systemGray : .systemRed
                    self.recordDot.alpha = isPaused ? 1
                        : (elapsed.truncatingRemainder(dividingBy: 1.0) < 0.55) ? 1 : 0.15
                    // Bars follow the real mic level sent with partials,
                    // with per-bar variation like Telegram's waveform;
                    // flat while paused.
                    for constraint in self.waveformHeights {
                        if isPaused {
                            constraint.constant = 4
                        } else {
                            let jitter = Double.random(in: 0.35...1.0)
                            constraint.constant = CGFloat(4 + 26 * min(1, self.micLevel * jitter + 0.08))
                        }
                    }
                    UIView.animate(withDuration: 0.12) { self.waveform.layoutIfNeeded() }
                }
            }
        } else {
            recordingStartedAt = nil
            accumulatedElapsed = 0
            micLevel = 0
            waveformTimer?.invalidate()
            waveformTimer = nil
        }
    }

    /// Pause: mic stops listening, text retained in the glass box,
    /// session stays alive. Resume = tap the mic again.
    @objc private func dictationPauseTapped() {
        if webRecording, !webPaused {
            webPaused = true
            webCapture.stop() // tracks off now: mic indicator off
            channel.send(ChannelMessage(type: "command", command: "webPause"))
            remoteState = .paused
            refreshStatus()
            return
        }
        guard effectiveState == .recording else { return }
        if channel.isConnected {
            channel.send(ChannelMessage(type: "command", command: "pause"))
        } else {
            DarwinNotify.post(DarwinNotify.pauseRecording)
        }
        remoteState = .paused
        refreshStatus()
    }

    /// Finish (checkmark): stop + transcribe, including from paused
    /// (delivers the full retained text exactly once).
    @objc private func finishTapped() {
        if webRecording { stopWebDictation(); return }
        if effectiveState == .paused {
            if channel.isConnected {
                channel.send(ChannelMessage(type: "command", command: "stop"))
            } else {
                DarwinNotify.post(DarwinNotify.stopRecording)
            }
            remoteState = .transcribing
            refreshStatus()
            return
        }
        if channel.isConnected { sendMicCommand() }
    }

    /// Expanding concentric translucent rings around the mic while
    /// recording (Telegram), spring-timed, staggered, looping.
    private func setRingsActive(_ active: Bool) {
        ringLayers.forEach { $0.removeFromSuperlayer() }
        ringLayers = []
        guard active else { return }
        micButton.superview?.layoutIfNeeded()
        let center = micButton.center
        for i in 0..<3 {
            let ring = CAShapeLayer()
            let r: CGFloat = 36
            ring.path = UIBezierPath(arcCenter: center, radius: r,
                                     startAngle: 0, endAngle: .pi * 2,
                                     clockwise: true).cgPath
            ring.fillColor = UIColor.label.withAlphaComponent(0.08).cgColor
            ring.strokeColor = UIColor.label.withAlphaComponent(0.15).cgColor
            ring.lineWidth = 1.5
            ring.opacity = 0
            micButton.superview?.layer.insertSublayer(ring, below: micButton.layer)
            ringLayers.append(ring)
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1.0; scale.toValue = 1.9
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 0.9, 0]; fade.keyTimes = [0, 0.25, 1]
            let group = CAAnimationGroup()
            group.animations = [scale, fade]
            group.duration = 1.8
            group.beginTime = CACurrentMediaTime() + Double(i) * 0.6
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            // Scale around mic centre, not layer origin.
            ring.position = center
            ring.bounds = CGRect(x: center.x - 36, y: center.y - 36, width: 72, height: 72)
            ring.add(group, forKey: "rings")
        }
    }

    @objc private func undoEnhanceTapped() {
        guard let original = preEnhanceText, let enhanced = enhancedText else { return }
        for _ in 0..<enhanced.count { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(original)
        previewLabel.text = original
        previewExpanded = true
        updatePanelHeight(animated: true, recording: false)
        scrollPreviewToLatest()
        lastDictatedText = original
        composerSeenRetained = false
        preEnhanceText = nil
        enhancedText = nil
        undoButton.isHidden = true
    }

    /// Glass shimmer while Enhance runs: a soft light sweep across
    /// the preview box, no status text and no coloured words (Rabee).
    private var shimmerLayer: CAGradientLayer?
    private func startEnhanceShimmer() {
        guard let box = previewBoxRef else { return }
        stopEnhanceShimmer()
        let layer = CAGradientLayer()
        layer.colors = [UIColor.clear.cgColor,
                        UIColor.white.withAlphaComponent(0.35).cgColor,
                        UIColor.clear.cgColor]
        layer.locations = [0, 0.5, 1]
        layer.startPoint = CGPoint(x: 0, y: 0.5)
        layer.endPoint = CGPoint(x: 1, y: 0.5)
        layer.frame = CGRect(x: -box.bounds.width, y: 0,
                             width: box.bounds.width, height: box.bounds.height)
        box.contentView.layer.addSublayer(layer)
        shimmerLayer = layer
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -box.bounds.width / 2
        sweep.toValue = box.bounds.width * 1.5
        sweep.duration = 1.1
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(sweep, forKey: "shimmer")
    }
    private func stopEnhanceShimmer() {
        shimmerLayer?.removeAllAnimations()
        shimmerLayer?.removeFromSuperlayer()
        shimmerLayer = nil
    }

    @objc private func enhanceTapped() {
        // Target segment: our last dictation if it is still the tail of
        // the composer; otherwise whatever precedes the cursor. WhatsApp
        // sometimes returns nil/truncated context — the old code then
        // silently did nothing, which read as a dead button.
        let context = textDocumentProxy.documentContextBeforeInput ?? ""
        let before: String
        if let last = lastDictatedText, !last.isEmpty,
           context.isEmpty || context.hasSuffix(last) {
            before = last
        } else {
            before = context
        }
        guard !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard pendingEnhance == nil else { return }
        // Smooth glass shimmer only — no status text, no green diff.
        preEnhanceText = nil
        enhanceButton.isEnabled = false
        startEnhanceShimmer()
        if channel.isConnected {
            let id = UUID().uuidString
            pendingEnhance = (id: id, before: before)
            channel.send(ChannelMessage(type: "enhanceRequest",
                                        text: before, id: id))
            // Safety net: if the app never answers, fall back locally
            // instead of leaving the button dead.
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                guard let self = self, self.pendingEnhance?.id == id else { return }
                self.pendingEnhance = nil
                let enhanced = RuleBasedEnhancer(removeFillers: self.removeFillers)
                    .enhance(before)
                self.applyEnhanced(before: before, enhanced: enhanced,
                                   mode: "timeout")
            }
        } else {
            let enhanced = RuleBasedEnhancer(removeFillers: removeFillers)
                .enhance(before)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.applyEnhanced(before: before, enhanced: enhanced,
                                    mode: "rules-offline")
            }
        }
    }

    /// Swap the composer segment for the enhanced text with a smooth
    /// crossfade in the glass box. No green diff, no status text;
    /// undo arrow only.
    private func applyEnhanced(before: String, enhanced: String, mode: String) {
        stopEnhanceShimmer()
        previewLabel.layer.removeAllAnimations()
        previewLabel.alpha = 1
        enhanceButton.isEnabled = true
        guard enhanced != before else { return }
        for _ in 0..<before.count { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(enhanced)
        // Finish -> Smart Enhance morph: modified words soft blue,
        // fading to normal; unchanged words stay normal throughout.
        let beforeWords = Set(before.split(separator: " ").map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "،.؟!:"))
        })
        let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .right
        let result = NSMutableAttributedString()
        for (i, word) in enhanced.split(separator: " ", omittingEmptySubsequences: false).enumerated() {
            if i > 0 { result.append(NSAttributedString(string: " ")) }
            let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: "،.؟!:"))
            let changed = !beforeWords.contains(bare)
            result.append(NSAttributedString(string: String(word), attributes: [
                .font: UIFont.systemFont(ofSize: 17),
                .foregroundColor: changed ? UIColor.systemBlue : UIColor.label,
                .paragraphStyle: paragraph,
            ]))
        }
        UIView.transition(with: previewLabel, duration: 0.5,
                          options: [.transitionCrossDissolve, .allowUserInteraction],
                          animations: { self.previewLabel.attributedText = result },
                          completion: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let self = self, self.previewLabel.text == enhanced else { return }
            UIView.transition(with: self.previewLabel, duration: 0.7,
                              options: [.transitionCrossDissolve, .allowUserInteraction],
                              animations: { self.previewLabel.text = enhanced },
                              completion: nil)
            self.previewLabel.textColor = .label
        }
        previewExpanded = true
        updatePanelHeight(animated: true, recording: false)
        scrollPreviewToLatest()
        if mode != "rules-instant" {
            preEnhanceText = preEnhanceText ?? before
            enhancedText = enhanced
            lastDictatedText = enhanced
            composerSeenRetained = false
            undoButton.isHidden = false
            undoButton.alpha = 0
            undoButton.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
            UIView.animate(withDuration: 0.45, delay: 0,
                           usingSpringWithDamping: 0.65, initialSpringVelocity: 0.8,
                           options: [],
                           animations: {
                               self.undoButton.alpha = 1
                               self.undoButton.transform = .identity
                               self.view.layoutIfNeeded()
                           },
                           completion: nil)
        } else {
            // Instant pass: remember the true original for undo; the
            // smart refine (or timeout) finalises state above.
            if preEnhanceText == nil { preEnhanceText = before }
            enhancedText = enhanced
            lastDictatedText = enhanced
            composerSeenRetained = false
        }
    }

    // MARK: - State / result insertion

    private var dictationActive: Bool {
        effectiveState == .recording || effectiveState == .paused
    }

    /// Effective state: localhost channel first, App Group as fallback.
    private var effectiveState: SharedStore.State {
        if webPaused { return .paused }
        if webRecording { return .recording }
        if channel.isConnected { return remoteState }
        if SharedStore.sessionAlive { return SharedStore.state }
        return .idle
    }

    /// Visible status inside the preview pill (statusLabel is hidden
    /// chrome); auto-hides after a few seconds.
    private func showStatus(_ text: String) {
        connectionLabel.text = text
        connectionLabel.textColor = .label
        connectionLabel.isHidden = false
        statusUntil = Date().addingTimeInterval(5)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self = self,
                  let until = self.statusUntil, Date() >= until else { return }
            self.connectionLabel.isHidden = true
        }
    }

    private func refreshStatus() {
        if statusUntil == nil || Date() >= statusUntil! {
            connectionLabel.isHidden = true
        }
        connectionLabel.textColor = channel.isConnected ? .systemGreen : .systemRed
        // App Group fallback result (socket result is handled in handle()).
        if !channel.isConnected,
           let text = SharedStore.resultText, let id = SharedStore.resultID,
           id != lastInsertedResultID, !text.isEmpty {
            lastInsertedResultID = id
            lastDictatedText = text
            composerSeenRetained = false
            textDocumentProxy.insertText(text)
            SharedStore.clearResult()
            previewLabel.text = text
            previewLabel.textColor = .label
            previewExpanded = true
            updatePanelHeight(animated: true, recording: false)
            scrollPreviewToLatest()
        }
        updateRecordingRow(recording: effectiveState == .recording,
                           paused: effectiveState == .paused)
        // Orange glass box appears only at recording start (fluid
        // spring like speech appearing), stays while text retained
        // for Enhance, hides when empty/idle.
        if let box = previewBoxRef {
            let hasText = !(previewLabel.text ?? "").isEmpty
            let shouldShow = effectiveState == .recording
                || effectiveState == .paused
                || effectiveState == .transcribing || hasText
            if shouldShow && box.isHidden {
                box.isHidden = false
                box.alpha = 0
                box.transform = CGAffineTransform(translationX: 0, y: 14)
                    .scaledBy(x: 0.96, y: 0.96)
                UIView.animate(withDuration: 0.55, delay: 0,
                               usingSpringWithDamping: 0.82,
                               initialSpringVelocity: 0.7,
                               options: [.curveEaseOut, .allowUserInteraction],
                               animations: {
                                   box.alpha = 1
                                   box.transform = .identity
                                   self.view.layoutIfNeeded()
                               }, completion: nil)
            } else if !shouldShow && !box.isHidden {
                UIView.animate(withDuration: 0.35, delay: 0,
                               options: [.curveEaseIn, .allowUserInteraction],
                               animations: {
                                   box.alpha = 0
                                   box.transform = CGAffineTransform(translationX: 0, y: 10)
                               }, completion: { _ in
                                   box.isHidden = true
                                   box.alpha = 1
                                   box.transform = .identity
                               })
            }
        }
        switch effectiveState {
        case .recording:
            micButton.backgroundColor = Self.primaryColor
            micButton.setImage(UIImage(systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)), for: .normal)
            micButton.layer.shadowColor = UIColor.black.cgColor
            let partial = channel.isConnected ? remotePartial : (SharedStore.partialText ?? "")
            if !partial.isEmpty, previewLabel.text != partial {
                setPreviewTextGradually(partial)
                previewExpanded = true
                updatePanelHeight(animated: true, recording: true)
                scrollPreviewToLatest()
            }
            // No status placeholder: live words stay visible the whole
            // time; the box is never overwritten by status text.
        case .paused:
            // Mic button is the resume control while paused.
            micButton.backgroundColor = Self.primaryColor
            micButton.setImage(UIImage(systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .regular)), for: .normal)
            micButton.layer.shadowColor = UIColor.black.cgColor
            let partial = channel.isConnected ? remotePartial : (SharedStore.partialText ?? "")
            if !partial.isEmpty, previewLabel.text != partial {
                setPreviewTextGradually(partial)
                previewExpanded = true
                updatePanelHeight(animated: true, recording: true)
                scrollPreviewToLatest()
            }
        case .transcribing:
            micButton.backgroundColor = Self.primaryColor
            micButton.setImage(UIImage(systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .regular)), for: .normal)
            statusLabel.text = "Transcribing…"
        case .armed, .done:
            micButton.backgroundColor = Self.primaryColor
            micButton.setImage(UIImage(systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .regular)), for: .normal)
        case .error:
            micButton.backgroundColor = Self.primaryColor
            micButton.setImage(UIImage(systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .regular)), for: .normal)
            statusLabel.text = remoteError ?? SharedStore.errorMessage ?? "Something went wrong"
        case .idle:
            micButton.backgroundColor = Self.primaryColor
            micButton.setImage(UIImage(systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .regular)), for: .normal)
            if previewLabel.textColor == .secondaryLabel {
                previewLabel.text = ""
                if previewExpanded {
                    previewExpanded = false
                    updatePanelHeight(animated: true, recording: false)
                }
            }
        }
    }

    // MARK: - Dynamic preview height (Telegram-style expansion)

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Re-measure when the width settles/changes (first layout, rotation).
        fogView.layer.sublayers?.first?.frame = fogView.bounds
        if abs(view.bounds.width - lastPreviewWidth) > 1, view.bounds.width > 0 {
            lastPreviewWidth = view.bounds.width
            updatePanelHeight(animated: false, recording: dictationActive)
        }
    }

    /// Height the glass preview box needs for the current text:
    /// compact when collapsed, otherwise the full multi-line text height
    /// capped at ~30% of the screen (panel total stays under ~55%),
    /// beyond which the text view scrolls internally.
    private func desiredPreviewHeight() -> CGFloat {
        let compact: CGFloat = 44
        guard previewExpanded else { return compact }
        let text = previewLabel.text ?? ""
        guard !text.isEmpty else { return compact }
        let panelWidth = view.bounds.width > 0 ? view.bounds.width : UIScreen.main.bounds.width
        // Stack padding 4+4, text view insets leading 40 + trailing
        // 12: measuring wider than the real text width under-counted
        // lines and clipped the last line (Rabee 2027-01-02).
        let textWidth = max(120, panelWidth - 4 - 24)
        let font = previewLabel.font ?? .systemFont(ofSize: 18)
        let measured = (text as NSString).boundingRect(
            with: CGSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font], context: nil).height
        // Cap at ~4 lines (Rabee 2027-01-02: scroll was never
        // seen because the box kept expanding to ~240pt / 10
        // lines, so content never exceeded bounds and scrolling
        // never engaged). Beyond 4 lines it definitely scrolls.
        let maxPreview: CGFloat = 104
        return min(max(compact, ceil(measured) + 16), maxPreview)
    }

    /// Grow/shrink the whole keyboard panel with the preview so the box
    /// expands above the host composer instead of clipping the text.
    private func updatePanelHeight(animated: Bool, recording: Bool) {
        guard let panel = panelHeightConstraint,
              let preview = previewHeightConstraint else { return }
        let previewHeight = desiredPreviewHeight()
        // Stack: 10+10 padding, preview, [recording row 44 + spacing 8],
        // control row 48, keys: 5 rows x 43 (Apple) + 4x11 row gaps = 259.
        let keysHeight: CGFloat =
            (keyPage == .numbers || keyPage == .symbols) ? 205 : 259
        let chrome: CGFloat = 20 + (recording ? 52 : 0) + 8 + 48 + 8
            + keysHeight + heightDelta
        let maxPanel = UIScreen.main.bounds.height * 0.68
        let panelHeight = min(chrome + previewHeight, maxPanel)
        let effectivePreview = panelHeight - chrome
        guard abs(panel.constant - panelHeight) > 0.5
                || abs(preview.constant - effectivePreview) > 0.5 else {
            scrollPreviewToLatest()
            return
        }
        let apply = {
            preview.constant = effectivePreview
            panel.constant = panelHeight
            self.view.layoutIfNeeded()
        }
        if animated {
            UIView.animate(withDuration: 0.45, delay: 0,
                           usingSpringWithDamping: 0.85, initialSpringVelocity: 0.6,
                           options: [.curveEaseOut, .allowUserInteraction],
                           animations: apply,
                           completion: { _ in self.scrollPreviewToLatest() })
        } else {
            apply()
            scrollPreviewToLatest()
        }
    }

    /// Keep the newest words visible once the box hits its max
    /// height — ONLY while auto-following (user at/near bottom).
    /// If he scrolled up to read, new partials never yank him down.
    private func scrollPreviewToLatest() {
        guard previewAutoFollow else { return }
        let textView = previewLabel
        guard textView.bounds.height > 0 else { return }
        textView.layoutIfNeeded()
        let bottom = textView.contentSize.height - textView.bounds.height
        guard bottom > 0 else { return }
        textView.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
    }

    // Manual glass-box scrolling (Rabee 2027-01-02): dragging up
    // to read pauses auto-follow; returning to the bottom resumes.
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if scrollView === previewLabel { previewAutoFollow = false }
    }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView,
                                  willDecelerate decelerate: Bool) {
        if scrollView === previewLabel, !decelerate {
            previewAutoFollow = previewIsNearBottom()
        }
    }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if scrollView === previewLabel {
            previewAutoFollow = previewIsNearBottom()
        }
    }

    private func previewIsNearBottom() -> Bool {
        let tv = previewLabel
        let bottom = tv.contentSize.height - tv.bounds.height
        return bottom <= 0 || tv.contentOffset.y >= bottom - 24
    }

    /// Legitimate keyboard-visible traits, sent to the app and logged
    /// in Diagnostics for calibration. No content is included (only
    /// lengths/flags). These do NOT reliably identify the host app
    /// today, so the app never guesses a return target from them.
    private func originSignals() -> String { "kbVersion=\(ownVersion) kbBundle=\(Bundle.main.bundleIdentifier ?? "?")" }

    private func openMainApp() {
        var components = URLComponents()
        components.scheme = "hamsa-kb"
        components.host = "dictate"
        components.queryItems = [URLQueryItem(name: "signals", value: originSignals())]
        guard let url = components.url else { return }
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:], completionHandler: nil)
                return
            }
            responder = current.next
        }
        extensionContext?.open(url, completionHandler: nil)
    }
}

// 0.4.32 build retrigger (runner queue cancelled previous run).
