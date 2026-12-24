import UIKit

/// Arabic keyboard with 🎙️ voice-to-text and ✨ enhance.
/// The mic button talks to the main app (which owns the microphone);
/// see AudioSessionManager for the session flow.
final class KeyboardViewController: UIInputViewController {
    private let statusLabel = UILabel()
    private let micButton = UIButton(type: .system)
    private var lastInsertedResultID: String?
    private var pollTimer: Timer?

    private let rows: [[String]] = [
        ["ض", "ص", "ث", "ق", "ف", "غ", "ع", "ه", "خ", "ح", "ج", "د"],
        ["ش", "س", "ي", "ب", "ل", "ا", "ت", "ن", "م", "ك", "ط"],
        ["ئ", "ء", "ؤ", "ر", "لا", "ى", "ة", "و", "ز", "ظ"],
    ]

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
        // Darwin notifications can be missed; poll shared state while visible.
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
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
        view.heightAnchor.constraint(equalToConstant: 272).isActive = true
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6),
        ])

        // Toolbar: mic, enhance, status
        let toolbar = UIStackView()
        toolbar.axis = .horizontal
        toolbar.spacing = 8
        toolbar.alignment = .center

        micButton.setTitle("🎙️", for: .normal)
        micButton.titleLabel?.font = .systemFont(ofSize: 24)
        micButton.backgroundColor = .systemBackground
        micButton.layer.cornerRadius = 8
        micButton.addTarget(self, action: #selector(micTapped), for: .touchUpInside)
        micButton.widthAnchor.constraint(equalToConstant: 64).isActive = true
        micButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        toolbar.addArrangedSubview(micButton)

        let enhanceButton = makeKey("✨ تحسين", fontSize: 16)
        enhanceButton.widthAnchor.constraint(equalToConstant: 92).isActive = true
        enhanceButton.addTarget(self, action: #selector(enhanceTapped), for: .touchUpInside)
        toolbar.addArrangedSubview(enhanceButton)

        statusLabel.font = .systemFont(ofSize: 14)
        statusLabel.textAlignment = .right
        statusLabel.numberOfLines = 2
        toolbar.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(toolbar)

        // Arabic letter rows (right-to-left visual order)
        for row in rows {
            let rowStack = UIStackView()
            rowStack.axis = .horizontal
            rowStack.spacing = 5
            rowStack.distribution = .fillEqually
            rowStack.semanticContentAttribute = .forceRightToLeft
            for letter in row {
                let key = makeKey(letter, fontSize: 20)
                key.addTarget(self, action: #selector(letterTapped(_:)), for: .touchUpInside)
                rowStack.addArrangedSubview(key)
            }
            if row == rows[2] {
                let delete = makeKey("⌫", fontSize: 18)
                delete.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)
                rowStack.addArrangedSubview(delete)
            }
            rowStack.heightAnchor.constraint(equalToConstant: 46).isActive = true
            stack.addArrangedSubview(rowStack)
        }

        // Bottom row: globe, punctuation, space, return
        let bottom = UIStackView()
        bottom.axis = .horizontal
        bottom.spacing = 5
        bottom.semanticContentAttribute = .forceRightToLeft

        let globe = makeKey("🌐", fontSize: 18)
        globe.widthAnchor.constraint(equalToConstant: 52).isActive = true
        globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        bottom.addArrangedSubview(globe)

        for punct in ["،", "؟", "."] {
            let key = makeKey(punct, fontSize: 20)
            key.widthAnchor.constraint(equalToConstant: 44).isActive = true
            key.addTarget(self, action: #selector(letterTapped(_:)), for: .touchUpInside)
            bottom.addArrangedSubview(key)
        }

        let space = makeKey("مسافة", fontSize: 16)
        space.addTarget(self, action: #selector(spaceTapped), for: .touchUpInside)
        bottom.addArrangedSubview(space)

        let ret = makeKey("⏎", fontSize: 18)
        ret.widthAnchor.constraint(equalToConstant: 64).isActive = true
        ret.addTarget(self, action: #selector(returnTapped), for: .touchUpInside)
        bottom.addArrangedSubview(ret)

        bottom.heightAnchor.constraint(equalToConstant: 46).isActive = true
        stack.addArrangedSubview(bottom)
    }

    private func makeKey(_ title: String, fontSize: CGFloat) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: fontSize)
        button.setTitleColor(.label, for: .normal)
        button.backgroundColor = .systemBackground
        button.layer.cornerRadius = 6
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.15
        button.layer.shadowOffset = CGSize(width: 0, height: 1)
        button.layer.shadowRadius = 0
        return button
    }

    // MARK: - Actions

    @objc private func letterTapped(_ sender: UIButton) {
        guard let title = sender.currentTitle else { return }
        textDocumentProxy.insertText(title)
    }
    @objc private func deleteTapped() { textDocumentProxy.deleteBackward() }
    @objc private func spaceTapped() { textDocumentProxy.insertText(" ") }
    @objc private func returnTapped() { textDocumentProxy.insertText("\n") }

    @objc private func micTapped() {
        if SharedStore.sessionAlive {
            switch SharedStore.state {
            case .recording:
                DarwinNotify.post(DarwinNotify.stopRecording)
                statusLabel.text = "عم حوّل الصوت لنص..."
            case .transcribing:
                statusLabel.text = "استنى شوي..."
            default:
                DarwinNotify.post(DarwinNotify.startRecording)
                statusLabel.text = "عم بسجّل... اضغط 🎙️ للإيقاف"
            }
        } else {
            // No live session: open the app, which arms + starts recording.
            statusLabel.text = "عم فتّح التطبيق لبدء الجلسة..."
            openMainApp()
        }
    }

    @objc private func enhanceTapped() {
        guard let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty else {
            statusLabel.text = "ما في نص قبل المؤشر لتحسينه"
            return
        }
        let enhancer = RuleBasedEnhancer(removeFillers: SharedStore.enhanceRemoveFillers)
        let enhanced = enhancer.enhance(before)
        guard enhanced != before else {
            statusLabel.text = "النص نظيف أصلاً ✓"
            return
        }
        for _ in 0..<before.count { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(enhanced)
        statusLabel.text = "تم التحسين ✨"
    }

    // MARK: - State / result insertion

    private func refreshStatus() {
        // Insert a finished transcription exactly once.
        if let text = SharedStore.resultText, let id = SharedStore.resultID,
           id != lastInsertedResultID, !text.isEmpty {
            lastInsertedResultID = id
            textDocumentProxy.insertText(text)
            SharedStore.clearResult()
        }
        switch SharedStore.state {
        case .recording:
            micButton.backgroundColor = .systemRed
            statusLabel.text = "🔴 عم بسجّل... اضغط 🎙️ للإيقاف"
        case .transcribing:
            micButton.backgroundColor = .systemOrange
            statusLabel.text = "عم حوّل الصوت لنص..."
        case .armed, .done:
            micButton.backgroundColor = .systemBackground
            statusLabel.text = "جاهز — اضغط 🎙️ واحكي"
        case .error:
            micButton.backgroundColor = .systemBackground
            statusLabel.text = SharedStore.errorMessage ?? "صار خطأ"
        case .idle:
            micButton.backgroundColor = .systemBackground
            statusLabel.text = SharedStore.sessionAlive
                ? "جاهز — اضغط 🎙️ واحكي"
                : "اضغط 🎙️ لبدء جلسة الإملاء"
        }
    }

    private func openMainApp() {
        guard let url = URL(string: "voicekeyboard://start") else { return }
        // Keyboard extensions cannot use UIApplication.shared; walk the
        // responder chain to find something that can open the URL.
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
