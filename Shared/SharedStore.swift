import Foundation

/// Shared state between the app and the keyboard extension, via App Group
/// UserDefaults + Darwin notifications (which cross process boundaries).
enum SharedStore {
    static let appGroup = "group.com.rabee.voicekeyboard"
    static var defaults: UserDefaults? { UserDefaults(suiteName: appGroup) }

    enum State: String {
        case idle, armed, recording, transcribing, done, error
    }

    private enum Key {
        static let state = "vk.state"
        static let resultText = "vk.resultText"
        static let resultID = "vk.resultID"
        static let heartbeat = "vk.heartbeat"
        static let errorMessage = "vk.errorMessage"
        static let enhanceRemoveFillers = "vk.enhanceRemoveFillers"
        static let partialText = "vk.partialText"
        static let keyboardHeightDelta = "vk.keyboardHeightDelta"
    }

    static var state: State {
        get { State(rawValue: defaults?.string(forKey: Key.state) ?? "") ?? .idle }
        set { defaults?.set(newValue.rawValue, forKey: Key.state) }
    }
    static var resultText: String? {
        get { defaults?.string(forKey: Key.resultText) }
        set { defaults?.set(newValue, forKey: Key.resultText) }
    }
    static var resultID: String? {
        get { defaults?.string(forKey: Key.resultID) }
        set { defaults?.set(newValue, forKey: Key.resultID) }
    }
    static var errorMessage: String? {
        get { defaults?.string(forKey: Key.errorMessage) }
        set { defaults?.set(newValue, forKey: Key.errorMessage) }
    }
    static var heartbeat: Date? {
        get {
            let t = defaults?.double(forKey: Key.heartbeat) ?? 0
            return t > 0 ? Date(timeIntervalSince1970: t) : nil
        }
        set { defaults?.set(newValue?.timeIntervalSince1970 ?? 0, forKey: Key.heartbeat) }
    }
    /// True when the main app's audio session is alive in the background.
    static var sessionAlive: Bool {
        guard let hb = heartbeat else { return false }
        return Date().timeIntervalSince(hb) < 6
    }
    static var enhanceRemoveFillers: Bool {
        get { defaults?.object(forKey: Key.enhanceRemoveFillers) as? Bool ?? true }
        set { defaults?.set(newValue, forKey: Key.enhanceRemoveFillers) }
    }
    /// Live partial transcription shown in the keyboard while dictating.
    static var partialText: String? {
        get { defaults?.string(forKey: Key.partialText) }
        set { defaults?.set(newValue, forKey: Key.partialText) }
    }
    /// User-chosen keyboard height adjustment (points, -64...+80),
    /// set only inside the HAMS app adjust screen; the keyboard
    /// extension reads it on appearance. No drag handle is ever
    /// shown on the real keyboard in chat apps (Rabee 2027-01-01).
    static var keyboardHeightDelta: Double {
        get { min(80, max(-64, defaults?.double(forKey: Key.keyboardHeightDelta) ?? 0)) }
        set { defaults?.set(min(80, max(-64, newValue)), forKey: Key.keyboardHeightDelta) }
    }
    static func clearResult() {
        resultText = nil
        resultID = nil
    }
}

enum DarwinNotify {
    static let startRecording = "com.rabee.voicekeyboard.startRecording"
    static let stopRecording = "com.rabee.voicekeyboard.stopRecording"
    static let stateChanged = "com.rabee.voicekeyboard.stateChanged"

    static func post(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString), nil, nil, true)
    }
    static func observe(_ name: String, callback: @escaping () -> Void) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        // Box the closure so it survives as an unmanaged pointer.
        let box = Unmanaged.passRetained(CallbackBox(callback))
        CFNotificationCenterAddObserver(
            center, box.toOpaque(),
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                Unmanaged<CallbackBox>.fromOpaque(observer).takeUnretainedValue().callback()
            },
            name as CFString, nil, .deliverImmediately)
    }
    private final class CallbackBox {
        let callback: () -> Void
        init(_ c: @escaping () -> Void) { callback = c }
    }
}
