import UIKit

/// Two-button dictation panel (no letter keys): 🎙️ dictate with a live
/// preview window (like Telegram), ✨ enhance. Dictation happens here,
/// inside the host app: the main app owns the microphone (keyboard
/// extensions cannot use it) and talks to this panel over a localhost
/// socket (LocalChannel), with App Group state as a fallback. The main
/// app is opened only once to activate a session.
final class KeyboardViewController: UIInputViewController {
    private let previewLabel = UILabel()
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
            self.refreshStatus()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func handle(_ message: ChannelMessage) {
        if let flag = message.removeFillers { removeFillers = flag }
        if let raw = message.state, let parsed = SharedStore.State(rawValue: raw) {
            remoteState = parsed
        }
        switch message.type {
        case "partial":
            remotePartial = message.text ?? ""
            remoteState = .recording
            if !remotePartial.isEmpty {
                previewLabel.text = remotePartial
                previewLabel.textColor = .label
            }
        case "result":
            remotePartial = ""
            insertResult(text: message.text, id: message.id)
        case "error":
            remoteError = message.text
            remoteState = .error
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

    private func insertResult(text: String?, id: String?) {
        if let id = id {
            // Ack first (even for empty text) so the app can close the
            // mic/session in per-dictation mode.
            channel.send(ChannelMessage(type: "ack", id: id))
            guard id != lastInsertedResultID else { return }
            lastInsertedResultID = id
        }
        guard let text = text, !text.isEmpty else { return }
        textDocumentProxy.insertText(text)
        previewLabel.text = text
        previewLabel.textColor = .label
    }

    // MARK: - UI

    private func buildUI() {
        view.backgroundColor = UIColor.systemGray5
        view.heightAnchor.constraint(equalToConstant: 240).isActive = true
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

        // Live preview window
        let previewBox = UIView()
        previewBox.backgroundColor = .systemBackground
        previewBox.layer.cornerRadius = 14
        previewLabel.font = .systemFont(ofSize: 18)
        previewLabel.textAlignment = .right
        previewLabel.numberOfLines = 3
        previewLabel.text = "اضغط 🎙️ واحكي، وكلامك بيظهر هون مباشرة"
        previewLabel.textColor = .secondaryLabel
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewBox.addSubview(previewLabel)
        NSLayoutConstraint.activate([
            previewLabel.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 12),
            previewLabel.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -12),
            previewLabel.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 8),
            previewLabel.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -8),
        ])
        connectionLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        connectionLabel.textAlignment = .right
        connectionLabel.translatesAutoresizingMaskIntoConstraints = false
        previewBox.addSubview(connectionLabel)
        NSLayoutConstraint.activate([
            connectionLabel.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 6),
            connectionLabel.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -12),
        ])
        previewBox.heightAnchor.constraint(equalToConstant: 84).isActive = true
        stack.addArrangedSubview(previewBox)

        // The two big buttons
        let buttons = UIStackView()
        buttons.axis = .horizontal
        buttons.spacing = 10
        buttons.distribution = .fillEqually
        buttons.semanticContentAttribute = .forceRightToLeft

        micButton.setTitle("🎙️ إملاء", for: .normal)
        micButton.titleLabel?.font = .systemFont(ofSize: 22, weight: .semibold)
        micButton.setTitleColor(.white, for: .normal)
        micButton.backgroundColor = .systemGreen
        micButton.layer.cornerRadius = 16
        micButton.addTarget(self, action: #selector(micTapped), for: .touchUpInside)
        buttons.addArrangedSubview(micButton)

        let enhanceButton = UIButton(type: .system)
        enhanceButton.setTitle("✨ تحسين", for: .normal)
        enhanceButton.titleLabel?.font = .systemFont(ofSize: 22, weight: .semibold)
        enhanceButton.setTitleColor(.white, for: .normal)
        enhanceButton.backgroundColor = .systemIndigo
        enhanceButton.layer.cornerRadius = 16
        enhanceButton.addTarget(self, action: #selector(enhanceTapped), for: .touchUpInside)
        buttons.addArrangedSubview(enhanceButton)

        buttons.heightAnchor.constraint(equalToConstant: 64).isActive = true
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

        let space = makeSmallKey("مسافة")
        space.addTarget(self, action: #selector(spaceTapped), for: .touchUpInside)
        bottom.addArrangedSubview(space)

        let ret = makeSmallKey("⏎")
        ret.addTarget(self, action: #selector(returnTapped), for: .touchUpInside)
        bottom.addArrangedSubview(ret)

        statusLabel.font = .systemFont(ofSize: 13)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .right
        bottom.addArrangedSubview(statusLabel)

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
            sendMicCommand()
            return
        }
        // Not connected yet: try once, briefly, before opening the app —
        // the session may be armed and the socket just needs a moment.
        // No known live session: open the app immediately, no waiting.
        if !SharedStore.sessionAlive {
            statusLabel.text = "لحظة، عم شغّل الميكروفون..."
            openMainApp()
            return
        }
        guard !micTapPending else { return }
        micTapPending = true
        statusLabel.text = "عم اتصل بهمسة..."
        channel.connect()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self = self else { return }
            self.micTapPending = false
            if self.channel.isConnected {
                self.sendMicCommand()
            } else if SharedStore.sessionAlive {
                // App Group fallback: session is armed, command via Darwin.
                self.sendDarwinCommand()
            } else {
                self.statusLabel.text = "لحظة، عم شغّل الميكروفون..."
                self.openMainApp()
            }
        }
    }

    private func sendMicCommand() {
        switch remoteState {
        case .recording:
            channel.send(ChannelMessage(type: "command", command: "stop"))
            remoteState = .transcribing
            statusLabel.text = "عم حوّل..."
        case .transcribing:
            statusLabel.text = "استنى شوي..."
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
            statusLabel.text = "عم حوّل..."
        case .transcribing:
            statusLabel.text = "استنى شوي..."
        default:
            DarwinNotify.post(DarwinNotify.startRecording)
        }
    }

    @objc private func enhanceTapped() {
        guard let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty else {
            statusLabel.text = "ما في نص لتحسينه"
            return
        }
        let enhancer = RuleBasedEnhancer(removeFillers: removeFillers)
        let enhanced = enhancer.enhance(before)
        guard enhanced != before else {
            statusLabel.text = "النص نظيف ✓"
            return
        }
        for _ in 0..<before.count { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(enhanced)
        statusLabel.text = "تم التحسين ✨"
    }

    // MARK: - State / result insertion

    /// Effective state: localhost channel first, App Group as fallback.
    private var effectiveState: SharedStore.State {
        if channel.isConnected { return remoteState }
        if SharedStore.sessionAlive { return SharedStore.state }
        return .idle
    }

    private func refreshStatus() {
        connectionLabel.text = channel.isConnected ? "● متصل بهمسة" : "○ غير متصل"
        connectionLabel.textColor = channel.isConnected ? .systemGreen : .systemRed
        // App Group fallback result (socket result is handled in handle()).
        if !channel.isConnected,
           let text = SharedStore.resultText, let id = SharedStore.resultID,
           id != lastInsertedResultID, !text.isEmpty {
            lastInsertedResultID = id
            textDocumentProxy.insertText(text)
            SharedStore.clearResult()
            previewLabel.text = text
            previewLabel.textColor = .label
        }
        switch effectiveState {
        case .recording:
            micButton.backgroundColor = .systemRed
            micButton.setTitle("⏹ إيقاف", for: .normal)
            statusLabel.text = "🔴 عم بسجّل — احكي"
            let partial = channel.isConnected ? remotePartial : (SharedStore.partialText ?? "")
            if !partial.isEmpty {
                previewLabel.text = partial
                previewLabel.textColor = .label
            } else {
                previewLabel.text = "عم بسمعك..."
                previewLabel.textColor = .secondaryLabel
            }
        case .transcribing:
            micButton.backgroundColor = .systemOrange
            micButton.setTitle("🎙️ إملاء", for: .normal)
            statusLabel.text = "عم حوّل الصوت لنص..."
        case .armed, .done:
            micButton.backgroundColor = .systemGreen
            micButton.setTitle("🎙️ إملاء", for: .normal)
            statusLabel.text = "✅ جاهز — اضغط 🎙️ واحكي هون"
        case .error:
            micButton.backgroundColor = .systemGreen
            micButton.setTitle("🎙️ إملاء", for: .normal)
            statusLabel.text = remoteError ?? SharedStore.errorMessage ?? "صار خطأ"
        case .idle:
            micButton.backgroundColor = .systemGreen
            micButton.setTitle("🎙️ إملاء", for: .normal)
            statusLabel.text = "اضغط 🎙️ وابدأ الإملاء"
            if previewLabel.textColor == .secondaryLabel {
                previewLabel.text = "اضغط 🎙️ واحكي، وكلامك بيظهر هون مباشرة"
            }
        }
    }

    private func openMainApp() {
        guard let url = URL(string: "voicekeyboard://dictate") else { return }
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
