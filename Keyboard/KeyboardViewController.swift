import UIKit

/// Two-button dictation panel (no letter keys): 🎙️ dictate with a live
/// preview window (like Telegram), ✨ enhance. The mic talks to the main
/// app, which owns the microphone; see AudioSessionManager.
final class KeyboardViewController: UIInputViewController {
    private let previewLabel = UILabel()
    private let statusLabel = UILabel()
    private let micButton = UIButton(type: .system)
    private var lastInsertedResultID: String?
    private var pollTimer: Timer?

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        DarwinNotify.observe(DarwinNotify.stateChanged) { [weak self] in
            DispatchQueue.main.async { self?.refreshStatus() }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshStatus()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pollTimer?.invalidate()
        pollTimer = nil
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
        if SharedStore.sessionAlive {
            switch SharedStore.state {
            case .recording:
                DarwinNotify.post(DarwinNotify.stopRecording)
                statusLabel.text = "عم حوّل..."
            case .transcribing:
                statusLabel.text = "استنى شوي..."
            default:
                DarwinNotify.post(DarwinNotify.startRecording)
            }
        } else {
            statusLabel.text = "عم فتّح التطبيق..."
            openMainApp()
        }
    }

    @objc private func enhanceTapped() {
        guard let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty else {
            statusLabel.text = "ما في نص لتحسينه"
            return
        }
        let enhancer = RuleBasedEnhancer(removeFillers: SharedStore.enhanceRemoveFillers)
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

    private func refreshStatus() {
        if let text = SharedStore.resultText, let id = SharedStore.resultID,
           id != lastInsertedResultID, !text.isEmpty {
            lastInsertedResultID = id
            textDocumentProxy.insertText(text)
            SharedStore.clearResult()
            previewLabel.text = text
            previewLabel.textColor = .label
        }
        switch SharedStore.state {
        case .recording:
            micButton.backgroundColor = .systemRed
            micButton.setTitle("⏹ إيقاف", for: .normal)
            statusLabel.text = "🔴 عم بسجّل"
            if let partial = SharedStore.partialText, !partial.isEmpty {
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
            statusLabel.text = "جاهز"
        case .error:
            micButton.backgroundColor = .systemGreen
            micButton.setTitle("🎙️ إملاء", for: .normal)
            statusLabel.text = SharedStore.errorMessage ?? "صار خطأ"
        case .idle:
            micButton.backgroundColor = .systemGreen
            micButton.setTitle("🎙️ إملاء", for: .normal)
            statusLabel.text = SharedStore.sessionAlive ? "جاهز" : "اضغط 🎙️ للبدء"
        }
    }

    private func openMainApp() {
        guard let url = URL(string: "voicekeyboard://start") else { return }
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
