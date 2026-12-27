import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var audio: AudioSessionManager
    @State private var removeFillers = SharedStore.enhanceRemoveFillers
    @State private var enhanceStyle = EnhanceStyle(
        rawValue: UserDefaults.standard.string(forKey: "vk.enhanceStyle") ?? "") ?? .enhance
    @ObservedObject private var enhanceModel = EnhanceModelManager.shared

    private var diagLines: [String] { Array(audio.diagLog.suffix(14).reversed()) }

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
                if audio.safeMode {
                    Section(header: Text("Safe mode")) {
                        Text("HAMS opened in safe mode after repeated launch crashes. Auto-activation and smart Enhance are paused; dictation still works with the Activate button below.")
                            .font(.footnote).foregroundColor(.orange)
                        Button("Exit safe mode") { audio.exitSafeMode() }
                    }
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
                Section(header: Text("Diagnostics")) {
                    Text("Session alive since: \(audio.sessionAliveSince?.formatted(date: .omitted, time: .standard) ?? "not active")")
                        .font(.footnote)
                    Text("Last event: \(audio.lastEvent)").font(.footnote)
                    Text("Last disconnect: \(audio.lastDisconnect)").font(.footnote)
                    Text("Origin: \(audio.originInfo)").font(.footnote)
                    Text("Keyboard: \(audio.keyboardInfo)").font(.footnote)
                    Text("Listener: \(audio.listenerInfo)").font(.footnote)
                    Text("Return: only to a confidently identified origin app — never guessed. Keep-alive normally means no return at all.").font(.footnote)
                    ForEach(diagLines.indices, id: \.self) { idx in
                        Text(diagLines[idx]).font(.system(size: 11, design: .monospaced))
                    }
                }
                if audio.state == .recording {
                    Section(header: Text("Recording")) {
                        Text("Recording — return to your chat")
                            .font(.headline)
                        Text("Your words are being captured. Switch back to the chat you came from, then stop from the HAMS keyboard. HAMS will not guess which app that was.")
                            .font(.footnote).foregroundColor(.secondary)
                        Button("Return to WhatsApp") { audio.openReturnApp(manualTarget: "whatsapp") }
                        Button("Return to Telegram") { audio.openReturnApp(manualTarget: "telegram") }
                        Button("Return to WhatsApp Business") { audio.openReturnApp(manualTarget: "business") }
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
                        Button("🎙️ Activate (stay ready in background)") {
                            audio.armSession(returnToWhatsApp: false)
                        }
                    }
                    Toggle("Close microphone after each dictation", isOn: $audio.closeAfterDictation)
                    Toggle("Stay ready in background (automatic, all day)", isOn: $audio.keepAliveEnabled)
                    Text("HAMS runs fully on your iPhone — free, private, offline. Dictate in WhatsApp, watch your words appear live, then polish them with Ai Enhance while keeping your dialect.")
                        .font(.footnote).foregroundColor(.secondary)
                    Text("After one activation HAMS stays ready in the background, so dictation in any app needs no switching and no choosing. If HAMS was killed, the first tap reopens it and recording starts here — return to your chat yourself; HAMS never guesses the app.")
                        .font(.footnote).foregroundColor(.secondary)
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
                    Picker("Style", selection: $enhanceStyle) {
                        ForEach(EnhanceStyle.allCases, id: \.self) { style in
                            Label(style.title, systemImage: style.symbol).tag(style)
                        }
                    }
                    .onChange(of: enhanceStyle) { newValue in
                        UserDefaults.standard.set(newValue.rawValue, forKey: "vk.enhanceStyle")
                    }
                    Toggle("Remove filler words", isOn: $removeFillers)
                        .onChange(of: removeFillers) { newValue in
                            SharedStore.enhanceRemoveFillers = newValue
                        }
                    Text("Smart Enhance restructures your idea, fixes misheard words from context and keeps your dialect. It runs on this iPhone only — your text never leaves the device.")
                        .font(.footnote).foregroundColor(.secondary)
                    if enhanceModel.isDownloaded {
                        Label("Smart model ready — Enhance restructures your idea on-device.",
                              systemImage: "checkmark.circle.fill")
                            .foregroundColor(.green).font(.footnote)
                        Button("Delete model", role: .destructive) { enhanceModel.deleteModel() }
                    } else if enhanceModel.isDownloading {
                        ProgressView(value: enhanceModel.progress) {
                            Text("Downloading smart model… \(Int(enhanceModel.progress * 100))%")
                        }
                        Button("Cancel download") { enhanceModel.cancel() }
                    } else {
                        Button("Download smart enhance model (~2.1 GB, once)") {
                            enhanceModel.download()
                        }
                        Text("One-time download on Wi-Fi. Until then, Enhance uses basic cleanup only.")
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
            .onAppear {
                audio.refreshMicPermission()
                enhanceModel.refresh()
                audio.autoActivateIfNeeded()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    audio.markLaunchStable()
                }
            }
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
