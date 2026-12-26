import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var audio: AudioSessionManager
    @State private var removeFillers = SharedStore.enhanceRemoveFillers
    @ObservedObject private var enhanceModel = EnhanceModelManager.shared

    private var versionText: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "HAMS \(v) (\(b))"
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("HAMS")) {
                    Text("Version \(versionText) — private, on-device voice keyboard")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Section(header: Text("Status")) {
                    HStack {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 12, height: 12)
                        Text(statusText)
                    }
                    if let deadline = audio.sessionDeadline,
                       audio.state == .armed || audio.state == .recording || audio.state == .done {
                        Text(audio.closeAfterDictation
                             ? "The microphone runs only while you dictate, then closes itself."
                             : "HAMS")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    if !audio.lastReturnAttempt.isEmpty {
                        Text(audio.lastReturnAttempt).font(.footnote).foregroundColor(.secondary)
                    }
                    if let error = audio.errorMessage {
                        Text(error).foregroundColor(.red).font(.footnote)
                    }
                }
                if audio.state == .recording || audio.state == .transcribing {
                    Section(header: Text("Live")) {
                        Text(audio.partialText)
                            .font(.title3)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .multilineTextAlignment(.trailing)
                    }
                }
                Section(header: Text("Controls")) {
                    if audio.state == .recording {
                        Button("⏹ Stop & transcribe") { audio.stopAndTranscribe() }
                    } else if audio.state == .armed || audio.state == .done {
                        Button("🎙️ Start recording here") { audio.beginRecording() }
                        Button("End session", role: .destructive) { audio.endSession() }
                    } else {
                        Button("🎙️ Activate & return to WhatsApp") {
                            audio.armSession(returnToWhatsApp: true)
                        }
                    }
                    Toggle("Close microphone after each dictation", isOn: $audio.closeAfterDictation)
                    Toggle("Stay ready in background (automatic, all day)", isOn: $audio.keepAliveEnabled)
                    Text("HAMS runs fully on your iPhone — free, private, offline. Dictate in WhatsApp, watch your words appear live, then polish them with Ai Enhance while keeping your dialect.")
                        .font(.footnote).foregroundColor(.secondary)
                    Text("Return is automatic: after one activation HAMS stays ready in the background, so dictation in any app needs no switching and no choosing.")
                        .font(.footnote).foregroundColor(.secondary)
                    Text(audio.closeAfterDictation
                             ? "The microphone runs only while you dictate, then closes itself."
                             : "HAMS")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    if !audio.lastReturnAttempt.isEmpty {
                        Text(audio.lastReturnAttempt).font(.footnote).foregroundColor(.secondary)
                    }
                    if let error = audio.errorMessage {
                        Text(error).foregroundColor(.red).font(.footnote)
                    }
                }
                if audio.state == .recording || audio.state == .transcribing {
                    Section(header: Text("Live")) {
                        Text(audio.partialText)
                            .font(.title3)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .multilineTextAlignment(.trailing)
                    }
                }
                Section(header: Text("Controls")) {
                    if audio.state == .recording {
                        Button("⏹ Stop & transcribe") { audio.stopAndTranscribe() }
                    } else if audio.state == .armed || audio.state == .done {
                        Button("🎙️ Start recording here") { audio.beginRecording() }
                        Button("End session", role: .destructive) { audio.endSession() }
                    } else {
                        Button("🎙️ Activate & return to WhatsApp") {
                            audio.armSession(returnToWhatsApp: true)
                        }
                    }
                    Toggle("Close microphone after each dictation", isOn: $audio.closeAfterDictation)
                    Toggle("Stay ready in background (automatic, all day)", isOn: $audio.keepAliveEnabled)
                    Text("HAMS runs fully on your iPhone — free, private, offline. Dictate in WhatsApp, watch your words appear live, then polish them with Ai Enhance while keeping your dialect.")
                        .font(.footnote).foregroundColor(.secondary)
                    Picker("Return to", selection: $audio.returnTarget) {
                        Text("WhatsApp").tag("regular")
                        Text("Business").tag("business")
                        Text("Telegram").tag("telegram")
                        Text("Notes").tag("notes")
                    }
                    .pickerStyle(.segmented)
                    Text("HAMS runs fully on your iPhone — free, private, offline. Dictate in WhatsApp, watch your words appear live, then polish them with Ai Enhance while keeping your dialect.")
                        .font(.footnote).foregroundColor(.secondary)
                    if audio.returnTarget == "regular" {
                        Picker("WhatsApp opening method", selection: $audio.returnMethod) {
                            Text("Universal").tag("universal")
                            Text("wa.me").tag("wame")
                            Text("Scheme").tag("scheme")
                            Text("consumer").tag("consumer")
                        }
                        Text("HAMS runs fully on your iPhone — free, private, offline. Dictate in WhatsApp, watch your words appear live, then polish them with Ai Enhance while keeping your dialect.")
                            .font(.footnote).foregroundColor(.secondary)
                        Button("Test return route") { audio.testReturnURL("whatsapp-consumer://app") }
                        Button("Test return route") { audio.testReturnURL("whatsapp-consumer://") }
                        Button("Test return route") { audio.testReturnURL("https://api.whatsapp.com/") }
                        Button("Test return route") { audio.testReturnURL("https://wa.me/") }
                        Button("Test return route") { audio.testReturnURL("whatsapp://app") }
                    }
                    Text(audio.closeAfterDictation
                         ? "HAMS"
                         : "HAMS")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if !audio.lastResult.isEmpty {
                    Section(header: Text("Last dictation")) {
                        Text(audio.lastResult)
                        Button("Copy (backup)") {
                            UIPasteboard.general.string = audio.lastResult
                        }
                        .font(.footnote)
                    }
                }
                Section(header: Text("✨ Ai Enhance")) {
                    Toggle("Remove filler words", isOn: $removeFillers)
                        .onChange(of: removeFillers) { newValue in
                            SharedStore.enhanceRemoveFillers = newValue
                        }
                    Text("HAMS runs fully on your iPhone — free, private, offline. Dictate in WhatsApp, watch your words appear live, then polish them with Ai Enhance while keeping your dialect.")
                        .font(.footnote).foregroundColor(.secondary)
                    if enhanceModel.isDownloaded {
                        Text("HAMS runs fully on your iPhone — free, private, offline. Dictate in WhatsApp, watch your words appear live, then polish them with Ai Enhance while keeping your dialect.")
                            .font(.footnote).foregroundColor(.secondary)
                        Button("Delete model", role: .destructive) { enhanceModel.deleteModel() }
                    } else if enhanceModel.isDownloading {
                        ProgressView(value: enhanceModel.progress) {
                            Text("HAMS runs fully on your iPhone — free, private, offline. Dictate in WhatsApp, watch your words appear live, then polish them with Ai Enhance while keeping your dialect.")
                        }
                        Button("Cancel download") { enhanceModel.cancel() }
                    } else {
                        Button("Download smart enhance model (~1 GB, once)") {
                            enhanceModel.download()
                        }
                        Text("HAMS runs fully on your iPhone — free, private, offline. Dictate in WhatsApp, watch your words appear live, then polish them with Ai Enhance while keeping your dialect.")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    if let e = enhanceModel.errorMessage {
                        Text(e).font(.footnote).foregroundColor(.red)
                    }
                }
                Section(header: Text("How it works")) {
                    Text("1. Add the HAMS keyboard in Settings → General → Keyboard → Keyboards, then turn on Allow Full Access.")
                    Text("2. In WhatsApp, switch to HAMS and tap the blue mic. Speak — your words appear live in the glass box.")
                    Text("3. Tap stop and the text lands in the message box. Tap ✨ Ai Enhance to polish it in your dialect, ↩︎ to undo.")
                    Text("Everything runs on your iPhone. No internet, no subscription, your voice never leaves the device.")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("HAMS")
            .onAppear { audio.refreshMicPermission() }
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private var statusText: String {
        switch audio.state {
        case .idle: return "Session not active"
        case .armed: return "Ready — tap 🎙️ in the keyboard"
        case .recording: return "Recording…"
        case .transcribing: return "Transcribing…"
        case .done: return "Done ✓"
        case .error: return "Error"
        }
    }
    private var statusColor: Color {
        switch audio.state {
        case .recording: return .red
        case .armed, .done: return .green
        case .transcribing: return .orange
        case .error: return .red
        case .idle: return .gray
        }
    }
}
