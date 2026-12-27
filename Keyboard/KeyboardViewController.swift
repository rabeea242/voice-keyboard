import UIKit

/// Two-button dictation panel (no letter keys): 🎙️ dictate with a live
/// preview window (like Telegram), ✨ enhance. Dictation happens here,
/// inside the host app: the main app owns the microphone (keyboard
/// extensions cannot use it) and talks to this panel over a localhost
/// socket (LocalChannel), with App Group state as a fallback. The main
/// app is opened only once to activate a session.
final class KeyboardViewController: UIInputViewController {
    /// Scrollable live preview: grows with the text (Telegram-style),
    /// then scrolls internally keeping the latest words visible.
    private let previewLabel = UITextView()
    private var panelHeightConstraint: NSLayoutConstraint?
    private var previewHeightConstraint: NSLayoutConstraint?
    /// True while dictation/enhanced text should keep the box expanded;
    /// false collapses it back to the compact placeholder height.
    private var previewExpanded = false
    private var lastPreviewWidth: CGFloat = 0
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
    private var micLevel: Double = 0
    private let enhanceButton = UIButton(type: .system)
    private let pauseButton = UIButton(type: .system)
    private var ringLayers: [CAShapeLayer] = []
    private var previewBoxRef: UIVisualEffectView?
    private let fogView = UIView()
    private let undoButton = UIButton(type: .system)
    private var preEnhanceText: String?
    private var enhancedText: String?
    /// Last dictated text inserted by us — Enhance targets this segment
    /// even if WhatsApp returns no/truncated documentContextBeforeInput.
    private var lastDictatedText: String?
    private var remoteVersion: String?
    /// In-flight smart Enhance request sent to the main app (LLM lives
    /// there; the keyboard extension cannot hold it).
    private var pendingEnhance: (id: String, before: String)?
    /// Telegram Ai styles: last chosen style is remembered; tapping
    /// Ai Enhance applies it, the chevron opens the All Styles menu.
    private var enhanceStyle: EnhanceStyle {
        get { EnhanceStyle(rawValue: UserDefaults.standard.string(forKey: "vk.enhanceStyle") ?? "") ?? .enhance }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "vk.enhanceStyle") }
    }
    private let stylesButton = UIButton(type: .system)
    private let stylesMenu = UIStackView()
    private var ownVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        channel.onMessage = { [weak self] message in
            DispatchQueue.main.async { self?.handle(message) }
        }
        channel.onConnectionChange = { [weak self] connected in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if !connected { self.remoteState = .idle }
                self.refreshStatus()
            }
        }
        DarwinNotify.observe(DarwinNotify.stateChanged) { [weak self] in
            DispatchQueue.main.async { self?.refreshStatus() }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updatePanelHeight(animated: false, recording: effectiveState == .recording)
        channel.connect()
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
        guard effectiveState != .recording, effectiveState != .transcribing,
              let last = lastDictatedText, !last.isEmpty else { return }
        let context = textDocumentProxy.documentContextBeforeInput ?? ""
        if !context.hasSuffix(last) {
            lastDictatedText = nil
            preEnhanceText = nil
            enhancedText = nil
            undoButton.isHidden = true
            clearPreview()
        }
    }

    private func clearPreview() {
        previewExpanded = false
        previewLabel.text = ""
        previewLabel.textColor = .secondaryLabel
        updatePanelHeight(animated: true, recording: false)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func handle(_ message: ChannelMessage) {
        if let flag = message.removeFillers { removeFillers = flag }
        if let v = message.version { remoteVersion = v }
        if let raw = message.state, let parsed = SharedStore.State(rawValue: raw) {
            remoteState = parsed
        }
        switch message.type {
        case "partial":
            remotePartial = message.text ?? ""
            remoteState = .recording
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
        case "enhanceResult":
            if let pending = pendingEnhance, message.id == pending.id,
               let enhanced = message.text {
                pendingEnhance = nil
                applyEnhanced(before: pending.before, enhanced: enhanced,
                              mode: message.enhanceMode ?? "rules")
            }
        case "state":
            if remoteState != .recording { remotePartial = "" }
            if let text = message.text, remoteState == .recording {
                remotePartial = text
            }
        default:
            break
        }
        refreshStatus()
    }

    /// Telegram-style gradual live text: new words fade in softly
    /// (~0.4s crossfade) instead of appearing instantly.
    private func setPreviewTextGradually(_ text: String) {
        guard previewLabel.text != text else { return }
        UIView.transition(with: previewLabel, duration: 0.4,
                          options: [.transitionCrossDissolve, .allowUserInteraction],
                          animations: { self.previewLabel.text = text },
                          completion: nil)
        previewLabel.textColor = .label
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
        textDocumentProxy.insertText(text)
        previewLabel.text = text
        previewLabel.textColor = .label
        previewExpanded = true
        updatePanelHeight(animated: true, recording: false)
        scrollPreviewToLatest()
        schedulePreviewCollapse(showing: text)
    }

    // MARK: - UI

    private func buildUI() {
        view.backgroundColor = UIColor.systemGray6
        let panelHeight = view.heightAnchor.constraint(equalToConstant: 220)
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
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
        ])

        // Live preview window: Telegram-composer-like glass box —
        // translucent blur material, continuous rounded corners, hairline
        // border + soft shadow, adaptive to light/dark.
        let previewBox = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
        previewBoxRef = previewBox
        previewBox.layer.cornerRadius = 22
        previewBox.layer.cornerCurve = .continuous
        previewBox.clipsToBounds = true
        previewBox.layer.borderWidth = 0.5
        previewBox.layer.borderColor = UIColor.separator.withAlphaComponent(0.6).cgColor
        previewBox.layer.shadowColor = UIColor.black.cgColor
        previewBox.layer.shadowOpacity = 0.08
        previewBox.layer.shadowRadius = 8
        previewBox.layer.shadowOffset = CGSize(width: 0, height: 2)
        // Foggy glow layer inside the glass box (Telegram): soft blue
        // radial wash that slowly builds and breathes while listening.
        fogView.isUserInteractionEnabled = false
        fogView.alpha = 0
        fogView.translatesAutoresizingMaskIntoConstraints = false
        let fog = CAGradientLayer()
        fog.type = .radial
        fog.colors = [UIColor.systemBlue.withAlphaComponent(0.38).cgColor,
                      UIColor.systemBlue.withAlphaComponent(0.10).cgColor,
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
        previewLabel.font = .systemFont(ofSize: 18)
        previewLabel.textAlignment = .right
        previewLabel.isEditable = false
        previewLabel.isSelectable = false
        previewLabel.isScrollEnabled = true
        previewLabel.showsVerticalScrollIndicator = false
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
        let previewHeight = previewBox.heightAnchor.constraint(equalToConstant: 64)
        previewHeight.isActive = true
        previewHeightConstraint = previewHeight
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
            bar.backgroundColor = .systemBlue
            bar.layer.cornerRadius = 2
            let h = bar.heightAnchor.constraint(equalToConstant: 6)
            h.isActive = true
            waveformHeights.append(h)
            waveformBars.append(bar)
            waveform.addArrangedSubview(bar)
        }
        waveform.isHidden = true // no waveform; blur/glow in text box instead
        recordingRow.addArrangedSubview(waveform)
        cancelButton.setTitle("Cancel", for: .normal)
        cancelButton.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        cancelButton.setTitleColor(.systemRed, for: .normal)
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        recordingRow.addArrangedSubview(cancelButton)
        recordingRow.heightAnchor.constraint(equalToConstant: 44).isActive = true
        recordingRow.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.55)
        recordingRow.layer.cornerRadius = 22
        recordingRow.layer.cornerCurve = .continuous
        recordingRow.layer.borderWidth = 0.5
        recordingRow.layer.borderColor = UIColor.separator.withAlphaComponent(0.6).cgColor
        recordingRow.isLayoutMarginsRelativeArrangement = true
        recordingRow.layoutMargins = UIEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
        recordingRow.isHidden = true
        stack.addArrangedSubview(recordingRow)

        // The two big buttons
        let buttons = UIStackView()
        buttons.axis = .horizontal
        buttons.spacing = 10
        buttons.distribution = .fill
        buttons.semanticContentAttribute = .forceRightToLeft

        // Telegram-style big blue circular mic button.
        micButton.setImage(UIImage(systemName: "mic.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)), for: .normal)
        micButton.tintColor = .white
        micButton.setTitleColor(.white, for: .normal)
        micButton.backgroundColor = .systemBlue
        micButton.layer.cornerRadius = 36
        micButton.layer.shadowColor = UIColor.systemBlue.cgColor
        micButton.layer.shadowOpacity = 0.35
        micButton.layer.shadowRadius = 10
        micButton.layer.shadowOffset = CGSize(width: 0, height: 3)
        micButton.widthAnchor.constraint(equalToConstant: 72).isActive = true
        micButton.heightAnchor.constraint(equalToConstant: 72).isActive = true
        micButton.addTarget(self, action: #selector(micTapped), for: .touchUpInside)
        buttons.addArrangedSubview(micButton)
        // Small blue pause circle (Telegram): stops + transcribes.
        pauseButton.setImage(UIImage(systemName: "pause.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .bold)), for: .normal)
        pauseButton.tintColor = .white
        pauseButton.titleLabel?.font = .systemFont(ofSize: 18)
        pauseButton.setTitleColor(.white, for: .normal)
        pauseButton.backgroundColor = .systemBlue
        pauseButton.layer.cornerRadius = 20
        pauseButton.widthAnchor.constraint(equalToConstant: 40).isActive = true
        pauseButton.heightAnchor.constraint(equalToConstant: 40).isActive = true
        pauseButton.isHidden = true
        pauseButton.addTarget(self, action: #selector(pauseTapped), for: .touchUpInside)
        buttons.addArrangedSubview(pauseButton)

        // Telegram-style «Ai Enhance» pill with sparkle.
        enhanceButton.setTitle("Ai Enhance", for: .normal)
        enhanceButton.setImage(UIImage(systemName: "sparkles", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        enhanceButton.tintColor = .white
        enhanceButton.titleLabel?.font = .systemFont(ofSize: 18, weight: .semibold)
        enhanceButton.setTitleColor(.white, for: .normal)
        enhanceButton.backgroundColor = .systemIndigo
        enhanceButton.layer.cornerRadius = 24
        enhanceButton.layer.shadowColor = UIColor.systemIndigo.cgColor
        enhanceButton.layer.shadowOpacity = 0.3
        enhanceButton.layer.shadowRadius = 8
        enhanceButton.layer.shadowOffset = CGSize(width: 0, height: 2)
        enhanceButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        enhanceButton.addTarget(self, action: #selector(enhanceTapped), for: .touchUpInside)
        buttons.addArrangedSubview(enhanceButton)
        // All Styles chevron (Telegram menu): Enhance / Translate
        // English / Voice / Formal / Corp / Tribal / Short / Biblical
        // / Viking / Zen.
        stylesButton.setImage(UIImage(systemName: "chevron.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)), for: .normal)
        stylesButton.tintColor = .white
        stylesButton.backgroundColor = .systemIndigo
        stylesButton.layer.cornerRadius = 24
        stylesButton.widthAnchor.constraint(equalToConstant: 48).isActive = true
        stylesButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        stylesButton.addTarget(self, action: #selector(stylesTapped), for: .touchUpInside)
        buttons.addArrangedSubview(stylesButton)
        undoButton.setImage(UIImage(systemName: "arrow.uturn.backward", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)), for: .normal)
        undoButton.titleLabel?.font = .systemFont(ofSize: 22, weight: .semibold)
        undoButton.setTitleColor(.label, for: .normal)
        undoButton.backgroundColor = .systemBackground
        undoButton.layer.cornerRadius = 24
        undoButton.isHidden = true
        undoButton.widthAnchor.constraint(equalToConstant: 56).isActive = true
        undoButton.addTarget(self, action: #selector(undoEnhanceTapped), for: .touchUpInside)
        buttons.addArrangedSubview(undoButton)

        buttons.alignment = .center
        buttons.heightAnchor.constraint(equalToConstant: 76).isActive = true
        stack.addArrangedSubview(buttons)

        // Essentials row: globe, delete, space, return + status
        let bottom = UIStackView()
        bottom.axis = .horizontal
        bottom.spacing = 6
        bottom.alignment = .center
        bottom.semanticContentAttribute = .forceRightToLeft

        let globe = makeSmallKey("🌐")
        globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        bottom.addArrangedSubview(globe)

        let delete = makeSmallKey("⌫")
        delete.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)
        bottom.addArrangedSubview(delete)

        let space = makeSmallKey("space")
        space.addTarget(self, action: #selector(spaceTapped), for: .touchUpInside)
        bottom.addArrangedSubview(space)

        let ret = makeSmallKey("⏎")
        ret.addTarget(self, action: #selector(returnTapped), for: .touchUpInside)
        bottom.addArrangedSubview(ret)

        // v0.3.2: no corner status text («Tap to dictate» removed).
        statusLabel.isHidden = true
        buildStylesMenu()

        bottom.heightAnchor.constraint(equalToConstant: 44).isActive = true
        stack.addArrangedSubview(bottom)
    }

    private func makeSmallKey(_ title: String) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 17)
        button.setTitleColor(.label, for: .normal)
        button.backgroundColor = .systemBackground
        button.layer.cornerRadius = 10
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return button
    }

    // MARK: - Actions

    @objc private func deleteTapped() { textDocumentProxy.deleteBackward() }
    @objc private func spaceTapped() { textDocumentProxy.insertText(" ") }
    @objc private func returnTapped() { textDocumentProxy.insertText("\n") }

    @objc private func micTapped() {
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
        pollForConnection(attemptsLeft: 16)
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
        }
    }

    private func sendDarwinCommand() {
        switch SharedStore.state {
        case .recording:
            DarwinNotify.post(DarwinNotify.stopRecording)
            statusLabel.text = "Transcribing…"
        case .transcribing:
            statusLabel.text = "One moment…"
        default:
            DarwinNotify.post(DarwinNotify.startRecording)
        }
    }

    @objc private func cancelTapped() {
        if channel.isConnected {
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

    private func updateRecordingRow(recording: Bool) {
        updatePanelHeight(animated: true, recording: recording)
        if recordingRow.isHidden == recording {
            setRingsActive(recording)
            // Soft foggy blur/glow inside the glass text box (Telegram),
            // pulsing gently while recording — replaces waveform bars.
            if let box = previewBoxRef {
                box.layer.shadowColor = UIColor.systemBlue.cgColor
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
                                   animations: { self.fogView.alpha = 0 },
                                   completion: nil)
                }
            }
            pauseButton.isHidden = !recording
            if recording {
                pauseButton.alpha = 0
                pauseButton.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
                UIView.animate(withDuration: 0.45, delay: 0.1,
                               usingSpringWithDamping: 0.65, initialSpringVelocity: 0.8,
                               options: [], animations: {
                                   self.pauseButton.alpha = 1
                                   self.pauseButton.transform = .identity
                               }, completion: nil)
            }
            // Smooth spring reveal/hide like Telegram's recording bar.
            recordingRow.alpha = recording ? 0 : 1
            recordingRow.transform = CGAffineTransform(translationX: 0, y: recording ? 10 : 0)
            recordingRow.isHidden = false
            UIView.animate(withDuration: 0.45, delay: 0,
                           usingSpringWithDamping: 0.8, initialSpringVelocity: 0.6,
                           options: [.curveEaseOut],
                           animations: {
                               self.recordingRow.alpha = recording ? 1 : 0
                               self.recordingRow.transform = recording ? .identity
                                   : CGAffineTransform(translationX: 0, y: 10)
                               self.view.layoutIfNeeded()
                           },
                           completion: { _ in
                               if !recording { self.recordingRow.isHidden = true }
                           })
        }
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
        if recording {
            if recordingStartedAt == nil { recordingStartedAt = Date() }
            // «Listening...» in the box until live speech appears.
            if remotePartial.isEmpty,
               previewLabel.text?.isEmpty != false || previewLabel.text == "Listening..." {
                previewLabel.text = "Listening..."
                previewLabel.textColor = .secondaryLabel
            }
            if waveformTimer == nil {
                waveformTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
                    guard let self = self else { return }
                    if let start = self.recordingStartedAt {
                        let elapsed = Date().timeIntervalSince(start)
                        let sec = Int(elapsed)
                        let hundredths = Int((elapsed - Double(sec)) * 100)
                        self.timerLabel.text = String(
                            format: "%d:%02d,%02d", sec / 60, sec % 60, hundredths)
                        // Blinking red dot (Telegram): ~1s cycle.
                        self.recordDot.alpha =
                            (elapsed.truncatingRemainder(dividingBy: 1.0) < 0.55) ? 1 : 0.15
                    }
                    // Bars follow the real mic level sent with partials,
                    // with per-bar variation like Telegram's waveform.
                    for constraint in self.waveformHeights {
                        let jitter = Double.random(in: 0.35...1.0)
                        constraint.constant = CGFloat(4 + 26 * min(1, self.micLevel * jitter + 0.08))
                    }
                    UIView.animate(withDuration: 0.12) { self.waveform.layoutIfNeeded() }
                }
            }
        } else {
            recordingStartedAt = nil
            micLevel = 0
            waveformTimer?.invalidate()
            waveformTimer = nil
        }
    }

    @objc private func pauseTapped() {
        // Telegram pause: finish this dictation (stop + transcribe).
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
            ring.fillColor = UIColor.systemBlue.withAlphaComponent(0.18).cgColor
            ring.strokeColor = UIColor.systemBlue.withAlphaComponent(0.35).cgColor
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

    // MARK: - Ai styles menu (Telegram All Styles)

    private func buildStylesMenu() {
        stylesMenu.axis = .vertical
        stylesMenu.spacing = 2
        stylesMenu.isHidden = true
        stylesMenu.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.97)
        stylesMenu.layer.cornerRadius = 18
        stylesMenu.layer.shadowColor = UIColor.black.cgColor
        stylesMenu.layer.shadowOpacity = 0.25
        stylesMenu.layer.shadowRadius = 12
        stylesMenu.isLayoutMarginsRelativeArrangement = true
        stylesMenu.layoutMargins = UIEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        stylesMenu.translatesAutoresizingMaskIntoConstraints = false
        let header = UILabel()
        header.text = "All Styles"
        header.font = .systemFont(ofSize: 17, weight: .semibold)
        header.textAlignment = .left
        stylesMenu.addArrangedSubview(header)
        var pairRow: UIStackView?
        for (index, style) in EnhanceStyle.allCases.enumerated() {
            if index % 2 == 0 {
                pairRow = UIStackView()
                pairRow?.axis = .horizontal
                pairRow?.spacing = 6
                pairRow?.distribution = .fillEqually
                stylesMenu.addArrangedSubview(pairRow!)
            }
            let row = UIButton(type: .system)
            row.setTitle("  \(style.title)", for: .normal)
            row.setImage(UIImage(systemName: style.symbol), for: .normal)
            row.titleLabel?.font = .systemFont(ofSize: 17)
            row.setTitleColor(.label, for: .normal)
            row.tintColor = .systemIndigo
            row.contentHorizontalAlignment = .left
            row.semanticContentAttribute = .forceLeftToRight
            row.heightAnchor.constraint(equalToConstant: 38).isActive = true
            row.tag = EnhanceStyle.allCases.firstIndex(of: style) ?? 0
            row.addTarget(self, action: #selector(styleChosen(_:)), for: .touchUpInside)
            pairRow?.addArrangedSubview(row)
        }
        view.addSubview(stylesMenu)
        NSLayoutConstraint.activate([
            stylesMenu.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -124),
            stylesMenu.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            stylesMenu.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
        ])
    }

    @objc private func stylesTapped() {
        let show = stylesMenu.isHidden
        // Grow the panel so the whole All Styles menu is visible
        // above the buttons, Telegram-style; shrink back on close.
        panelHeightConstraint?.constant = show ? 470 : 220
        UIView.animate(withDuration: 0.35) { self.view.layoutIfNeeded() }
        stylesMenu.isHidden = false
        stylesMenu.alpha = show ? 0 : 1
        stylesMenu.transform = show ? CGAffineTransform(translationX: 0, y: 16) : .identity
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.85,
                       initialSpringVelocity: 0.6, options: [],
                       animations: {
                           self.stylesMenu.alpha = show ? 1 : 0
                           self.stylesMenu.transform = show ? .identity
                               : CGAffineTransform(translationX: 0, y: 16)
                       }, completion: { _ in
                           if !show { self.stylesMenu.isHidden = true }
                       })
    }

    @objc private func styleChosen(_ sender: UIButton) {
        let style = EnhanceStyle.allCases[sender.tag]
        enhanceStyle = style
        enhanceButton.setTitle(style == .enhance ? "Ai Enhance" : style.title, for: .normal)
        stylesMenu.isHidden = true
        panelHeightConstraint?.constant = 220
        enhanceTapped()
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
        preEnhanceText = nil
        enhancedText = nil
        undoButton.isHidden = true
        statusLabel.text = "Original restored ↩︎"
    }

    /// Preview after Enhance: words changed/added vs the original are
    /// GREEN (Rabee), unchanged words normal. Composer text is plain.
    /// Word-level LCS diff; punctuation-only differences do not count
    /// as a changed word.
    private func setPreviewEnhanced(original: String, enhanced: String) {
        func tokens(_ text: String) -> [String] {
            text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        }
        func norm(_ token: String) -> String {
            token.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?؟،؛:«»()\""))
        }
        let a = tokens(original).map(norm)
        let b = tokens(enhanced)
        let bn = b.map(norm)
        // LCS table
        var dp = Array(repeating: Array(repeating: 0, count: bn.count + 1),
                       count: a.count + 1)
        if !a.isEmpty && !bn.isEmpty {
            for i in stride(from: a.count - 1, through: 0, by: -1) {
                for j in stride(from: bn.count - 1, through: 0, by: -1) {
                    dp[i][j] = a[i] == bn[j] ? dp[i + 1][j + 1] + 1
                                              : max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }
        var unchanged = Set<Int>()
        var i = 0, j = 0
        while i < a.count && j < bn.count {
            if a[i] == bn[j] { unchanged.insert(j); i += 1; j += 1 }
            else if dp[i + 1][j] >= dp[i][j + 1] { i += 1 }
            else { j += 1 }
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        let result = NSMutableAttributedString()
        for (index, token) in b.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: " "))
            }
            let changed = !unchanged.contains(index)
            result.append(NSAttributedString(string: token, attributes: [
                .font: UIFont.systemFont(ofSize: 18,
                                         weight: changed ? .semibold : .regular),
                .foregroundColor: changed ? UIColor.systemGreen : UIColor.label,
                .paragraphStyle: paragraph,
            ]))
        }
        previewLabel.attributedText = result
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
        guard !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            statusLabel.text = "Nothing to enhance — dictate first"
            return
        }
        guard pendingEnhance == nil else { return }
        // Telegram-style "Enhancing..." shimmer while the main app
        // restructures the idea with the on-device LLM (or the
        // deterministic layer if the model is not downloaded yet).
        statusLabel.text = "✨ Enhancing…"
        enhanceButton.isEnabled = false
        UIView.animate(withDuration: 0.35, delay: 0, options: [.autoreverse, .repeat],
                       animations: { self.previewLabel.alpha = 0.35 })
        if channel.isConnected {
            let id = UUID().uuidString
            pendingEnhance = (id: id, before: before)
            channel.send(ChannelMessage(type: "enhanceRequest",
                                        text: before, id: id,
                                        style: enhanceStyle.rawValue))
            // Safety net: if the app never answers, fall back locally
            // instead of leaving the button dead.
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self = self, self.pendingEnhance?.id == id else { return }
                self.pendingEnhance = nil
                let enhanced = RuleBasedEnhancer(removeFillers: self.removeFillers)
                    .enhance(before)
                self.applyEnhanced(before: before, enhanced: enhanced,
                                   mode: "rules-fallback")
            }
        } else {
            let enhanced = RuleBasedEnhancer(removeFillers: removeFillers)
                .enhance(before)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                self?.applyEnhanced(before: before, enhanced: enhanced,
                                    mode: "rules-offline")
            }
        }
    }

    /// Swap the composer segment for the enhanced text: green diff in
    /// the preview, undo arrow, honest status for which engine ran.
    private func applyEnhanced(before: String, enhanced: String, mode: String) {
        previewLabel.layer.removeAllAnimations()
        previewLabel.alpha = 1
        enhanceButton.isEnabled = true
        guard enhanced != before else {
            statusLabel.text = "Already polished ✓"
            return
        }
        for _ in 0..<before.count { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(enhanced)
        setPreviewEnhanced(original: before, enhanced: enhanced)
        previewExpanded = true
        updatePanelHeight(animated: true, recording: false)
        scrollPreviewToLatest()
        preEnhanceText = before
        enhancedText = enhanced
        lastDictatedText = enhanced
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
        switch mode {
        case "llm":
            statusLabel.text = "Enhanced ✨"
        case "rules":
            statusLabel.text = "Enhanced (basic) — download the smart model in HAMS"
        case "rules-offline":
            statusLabel.text = "Enhanced (basic) — open HAMS for smart enhance"
        default:
            statusLabel.text = "Enhanced (basic) — smart model unavailable"
        }
    }

    // MARK: - State / result insertion

    /// Effective state: localhost channel first, App Group as fallback.
    private var effectiveState: SharedStore.State {
        if channel.isConnected { return remoteState }
        if SharedStore.sessionAlive { return SharedStore.state }
        return .idle
    }

    private func refreshStatus() {
        connectionLabel.isHidden = true
        connectionLabel.textColor = channel.isConnected ? .systemGreen : .systemRed
        // App Group fallback result (socket result is handled in handle()).
        if !channel.isConnected,
           let text = SharedStore.resultText, let id = SharedStore.resultID,
           id != lastInsertedResultID, !text.isEmpty {
            lastInsertedResultID = id
            lastDictatedText = text
            textDocumentProxy.insertText(text)
            SharedStore.clearResult()
            previewLabel.text = text
            previewLabel.textColor = .label
            previewExpanded = true
            schedulePreviewCollapse(showing: text)
        }
        updateRecordingRow(recording: effectiveState == .recording)
        switch effectiveState {
        case .recording:
            micButton.backgroundColor = .systemBlue
            micButton.setImage(UIImage(systemName: "waveform",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 30, weight: .bold)), for: .normal)
            micButton.layer.shadowColor = UIColor.systemRed.cgColor
            let partial = channel.isConnected ? remotePartial : (SharedStore.partialText ?? "")
            if !partial.isEmpty, previewLabel.text != partial {
                setPreviewTextGradually(partial)
                previewExpanded = true
                updatePanelHeight(animated: true, recording: true)
                scrollPreviewToLatest()
            }
            // No status placeholder: live words stay visible the whole
            // time; the box is never overwritten by status text.
        case .transcribing:
            micButton.backgroundColor = .systemOrange
            micButton.setImage(UIImage(systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)), for: .normal)
            statusLabel.text = "Transcribing…"
        case .armed, .done:
            micButton.backgroundColor = .systemBlue
            micButton.setImage(UIImage(systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)), for: .normal)
        case .error:
            micButton.backgroundColor = .systemBlue
            micButton.setImage(UIImage(systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)), for: .normal)
            statusLabel.text = remoteError ?? SharedStore.errorMessage ?? "Something went wrong"
        case .idle:
            micButton.backgroundColor = .systemBlue
            micButton.setImage(UIImage(systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)), for: .normal)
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
            updatePanelHeight(animated: false, recording: effectiveState == .recording)
        }
    }

    /// Height the glass preview box needs for the current text:
    /// compact when collapsed, otherwise the full multi-line text height
    /// capped at ~30% of the screen (panel total stays under ~55%),
    /// beyond which the text view scrolls internally.
    private func desiredPreviewHeight() -> CGFloat {
        let compact: CGFloat = 64
        guard previewExpanded else { return compact }
        let text = previewLabel.text ?? ""
        guard !text.isEmpty else { return compact }
        let panelWidth = view.bounds.width > 0 ? view.bounds.width : UIScreen.main.bounds.width
        let textWidth = max(120, panelWidth - 20 - 24) // stack + box insets
        let font = previewLabel.font ?? .systemFont(ofSize: 18)
        let measured = (text as NSString).boundingRect(
            with: CGSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font], context: nil).height
        let maxPreview = max(140, min(240, UIScreen.main.bounds.height * 0.30))
        return min(max(compact, ceil(measured) + 16), maxPreview)
    }

    /// Grow/shrink the whole keyboard panel with the preview so the box
    /// expands above the host composer instead of clipping the text.
    private func updatePanelHeight(animated: Bool, recording: Bool) {
        guard let panel = panelHeightConstraint,
              let preview = previewHeightConstraint else { return }
        let previewHeight = desiredPreviewHeight()
        // Stack: 10+10 padding, preview, [recording row 44 + spacing 8],
        // buttons 76, bottom row 44, two 8pt spacings.
        let chrome: CGFloat = 20 + (recording ? 52 : 0) + 8 + 76 + 8 + 44
        let maxPanel = UIScreen.main.bounds.height * 0.55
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

    /// Keep the newest words visible once the box hits its max height.
    private func scrollPreviewToLatest() {
        let textView = previewLabel
        guard textView.bounds.height > 0 else { return }
        let bottom = textView.contentSize.height - textView.bounds.height
        guard bottom > 0 else { return }
        textView.setContentOffset(CGPoint(x: 0, y: bottom), animated: true)
    }

    /// After the final text is inserted into the composer, show it in
    /// full briefly, then shrink the panel back to compact.
    private func schedulePreviewCollapse(showing text: String) {
        // Clear the preview shortly after insertion (the text now lives
        // in the composer). Enhance/undo state is kept until the
        // message is sent — detectComposerSent() clears that.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self = self,
                  self.effectiveState != .recording,
                  self.effectiveState != .transcribing else { return }
            self.clearPreview()
        }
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
