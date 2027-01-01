import SwiftUI
import UIKit

/// Professional app structure (Rabee, 2026-12-27): clean main page —
/// status, Activate, and rows that navigate to their own pages
/// (Ai Enhance, Controls, Diagnostics, How it works). No section
/// dumps its details inline on the main page.
struct ContentView: View {
    @EnvironmentObject var audio: AudioSessionManager
    @ObservedObject private var enhanceModel = EnhanceModelManager.shared

    private var versionText: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "HAMS \(v) (\(b))"
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack(spacing: 12) {
                        Circle().fill(statusColor).frame(width: 12, height: 12)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(statusText).font(.headline)
                            Text("Version \(versionText)")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    }
                    if audio.state == .paused {
                        Text("Dictation paused — tap the mic in the keyboard to resume, or finish here")
                            .font(.subheadline)
                        if !audio.partialText.isEmpty {
                            Text(audio.partialText)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .multilineTextAlignment(.trailing)
                        }
                        Button { audio.resumeRecording() } label: { Label("Resume recording", systemImage: "mic.fill") }
                        Button { audio.stopAndTranscribe() } label: { Label("Stop & transcribe", systemImage: "stop.circle.fill") }
                    } else if audio.state == .recording {
                        Text("Recording — return to your chat")
                            .font(.subheadline)
                        if !audio.partialText.isEmpty {
                            Text(audio.partialText)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .multilineTextAlignment(.trailing)
                        }
                        Button("Return to WhatsApp") { audio.openReturnApp(manualTarget: "whatsapp") }
                        Button("Return to Telegram") { audio.openReturnApp(manualTarget: "telegram") }
                        Button("Return to WhatsApp Business") { audio.openReturnApp(manualTarget: "business") }
                        Button { audio.stopAndTranscribe() } label: { Label("Stop & transcribe", systemImage: "stop.circle.fill") }
                    } else if audio.state == .armed || audio.state == .done {
                        Button { audio.beginRecording() } label: { Label("Start recording here", systemImage: "mic.fill") }
                    } else {
                        Button {
                            audio.armSession(returnToWhatsApp: false)
                        } label: {
                            Label("Activate (stay ready in background)", systemImage: "mic.fill")
                        }
                    }
                    Text(audio.sessionReadyText)
                        .font(.footnote).foregroundColor(.secondary)
                    if let error = audio.errorMessage {
                        Text(error).foregroundColor(.red).font(.footnote)
                    }
                }

                if audio.safeMode {
                    Section {
                        Label("Safe mode is on after repeated launch crashes.",
                              systemImage: "exclamationmark.triangle")
                            .foregroundColor(.orange).font(.footnote)
                        Button("Exit safe mode") { audio.exitSafeMode() }
                    }
                }

                Section {
                    NavigationLink {
                        EnhancePage()
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Ai Enhance")
                                Text(enhanceModel.hasAnyModel
                                     ? "Enhance model ready"
                                     : "Enhance model not downloaded")
                                    .font(.footnote).foregroundColor(.secondary)
                            }
                        } icon: {
                            Image(systemName: "sparkles").foregroundColor(.indigo)
                        }
                    }
                    NavigationLink {
                        ControlsPage()
                    } label: {
                        Label("Controls", systemImage: "slider.horizontal.3")
                    }
                    NavigationLink {
                        DiagnosticsPage()
                    } label: {
                        Label("Diagnostics", systemImage: "stethoscope")
                    }
                    NavigationLink {
                        HowItWorksPage()
                    } label: {
                        Label("How it works", systemImage: "questionmark.circle")
                    }
                    NavigationLink {
                        AboutPage(versionText: versionText)
                    } label: {
                        Label("About", systemImage: "info.circle")
                    }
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
        case .armed: return "Ready — tap the mic in the keyboard"
        case .recording: return "Recording…"
        case .paused: return "Paused — mic off, text retained"
        case .transcribing: return "Transcribing…"
        case .done: return "Done ✓"
        case .error: return "Error"
        }
    }
    private var statusColor: Color {
        switch audio.state {
        case .recording: return .red
        case .armed, .done: return .green
        case .paused: return .yellow
        case .transcribing: return .orange
        case .error: return .red
        case .idle: return .gray
        }
    }
}

// MARK: - Sub-pages

private struct EnhancePage: View {
    @State private var removeFillers = SharedStore.enhanceRemoveFillers
    @ObservedObject private var enhanceModel = EnhanceModelManager.shared

    var body: some View {
        Form {
            Section {
                Text("Smart Enhance restructures your idea, fixes misheard words from context and keeps your dialect. It runs on this iPhone only — your text never leaves the device.")
                    .font(.footnote).foregroundColor(.secondary)
                Toggle("Remove filler words", isOn: $removeFillers)
                    .onChange(of: removeFillers) { newValue in
                        SharedStore.enhanceRemoveFillers = newValue
                    }
            }
            Section(header: Text("Enhance model")) {
                Picker("Model", selection: $enhanceModel.selected) {
                    Text("Fast — 1.5B, ~1 GB (recommended)").tag("fast")
                    Text("Smart — 3B, ~2.1 GB, slower").tag("smart")
                }
                if enhanceModel.isDownloaded {
                    Label("Model ready — Enhance restructures your idea on-device.",
                          systemImage: "checkmark.circle.fill")
                        .foregroundColor(.green).font(.footnote)
                    Button("Delete model", role: .destructive) { enhanceModel.deleteModel() }
                } else if enhanceModel.isDownloading {
                    ProgressView(value: enhanceModel.progress) {
                        Text("Downloading model… \(Int(enhanceModel.progress * 100))%")
                    }
                    Button("Cancel download") { enhanceModel.cancel() }
                } else {
                    Button(enhanceModel.selected == "smart"
                           ? "Download smart model (~2.1 GB, once)"
                           : "Download fast model (~1 GB, once)") {
                        enhanceModel.download()
                    }
                    Text("One-time download on Wi-Fi, keep HAMS open. Until then, Enhance uses basic cleanup only.")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if let e = enhanceModel.errorMessage {
                    Text(e).font(.footnote).foregroundColor(.red)
                }
            }
        }
        .navigationTitle("Ai Enhance")
        .onAppear { enhanceModel.refresh() }
    }
}

private struct ControlsPage: View {
    @EnvironmentObject var audio: AudioSessionManager

    var body: some View {
        Form {
            Section {
                Toggle("Close microphone after each dictation", isOn: $audio.closeAfterDictation)
                Toggle("Stay ready in background (automatic, all day)", isOn: $audio.keepAliveEnabled)
                Toggle("Web Capture (record inside keyboard)", isOn: $audio.webCaptureEnabled)
                Toggle("Key click sound", isOn: $audio.keyClickSoundEnabled)
                NavigationLink {
                    AdjustKeyboardSizePage()
                } label: {
                    Label("Adjust keyboard size", systemImage: "arrow.up.and.down")
                }
                Text(audio.sessionReadyText)
                    .font(.footnote).foregroundColor(.secondary)
                if audio.state == .armed || audio.state == .done {
                    Button("End session", role: .destructive) { audio.endSession() }
                }
            }
            Section {
                Text("Web Capture records inside the keyboard itself: no session, orange dot only while recording. Off = background session mode.")
                    .font(.footnote).foregroundColor(.secondary)
                Text("After one activation HAMS stays ready in the background, so dictation in any app needs no switching and no choosing. If HAMS was killed, the first tap reopens it and recording starts here — return to your chat yourself; HAMS never guesses the app.")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
        .navigationTitle("Controls")
    }
}

private struct DiagnosticsPage: View {
    @EnvironmentObject var audio: AudioSessionManager

    var body: some View {
        Form {
            Section(header: Text("Session")) {
                Text(audio.sessionReadyText).font(.footnote)
                Text("Session alive since: \(audio.sessionAliveSince?.formatted(date: .omitted, time: .standard) ?? "not active")")
                    .font(.footnote)
                Text("Last event: \(audio.lastEvent)").font(.footnote)
                Text("Last disconnect: \(audio.lastDisconnect)").font(.footnote)
                Text("Origin: \(audio.originInfo)").font(.footnote)
                Text("Keyboard: \(audio.keyboardInfo)").font(.footnote)
                Text("Listener: \(audio.listenerInfo)").font(.footnote)
                if !audio.lastReturnAttempt.isEmpty {
                    Text(audio.lastReturnAttempt).font(.footnote)
                }
                Text("Return: only to a confidently identified origin app — never guessed. Keep-alive normally means no return at all.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Section(header: Text("Event log")) {
                ForEach(Array(audio.diagLog.suffix(20).reversed().enumerated()),
                        id: \.offset) { _, line in
                    Text(line).font(.system(size: 11, design: .monospaced))
                }
            }
        }
        .navigationTitle("Diagnostics")
    }
}

private struct HowItWorksPage: View {
    var body: some View {
        Form {
            Section {
                Text("1. Add the HAMS keyboard in Settings → General → Keyboard → Keyboards, then turn on Allow Full Access.")
                Text("2. In WhatsApp, switch to HAMS and tap the blue mic. Speak — your words appear live in the glass box.")
                Text("3. Tap stop and the text lands in the message box. Tap ✨ Ai Enhance to polish it in your dialect, ↩︎ to undo.")
                Text("Everything runs on your iPhone. No internet, no subscription, your voice never leaves the device.")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
        .navigationTitle("How it works")
    }
}

private struct AboutPage: View {
    let versionText: String

    var body: some View {
        Form {
            Section {
                VStack(spacing: 6) {
                    Text("HAMS")
                        .font(.system(size: 34, weight: .light, design: .serif))
                        .tracking(8)
                    Text(versionText)
                        .font(.footnote).foregroundColor(.secondary)
                        .tracking(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            Section(header: Text("Developer")) {
                Text("Ahmad Rabeea Omaish")
                    .font(.system(size: 22, weight: .regular, design: .serif))
                    .tracking(0.5)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 6)
            }
            Section {
                Text("HAMS is a private, on-device voice keyboard. Your voice and text stay on your iPhone.")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
        .navigationTitle("About")
    }
}


/// Keyboard size adjustment lives ONLY here in the app (Rabee
/// 2027-01-01): drag the line on the preview, the size is saved to
/// shared defaults, and the real keyboard in WhatsApp/etc. opens
/// at that height with no handle shown there.
private struct AdjustKeyboardSizePage: View {
    @State private var delta: Double = SharedStore.keyboardHeightDelta
    @State private var dragStart: Double = 0

    private var rowH: CGFloat { 47 + CGFloat(delta) / 5 }
    private var numH: CGFloat { 38 + CGFloat(delta) / 5 }

    var body: some View {
        VStack(spacing: 16) {
            Text("Drag the line up or down to set the keyboard height. It is saved automatically and used in WhatsApp and every app — no line is shown there.")
                .font(.footnote).foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            // Drag line (only visible on this screen).
            Capsule()
                .fill(Color.secondary.opacity(0.6))
                .frame(width: 56, height: 6)
                .frame(maxWidth: .infinity, minHeight: 34)
                .contentShape(Rectangle())
                .gesture(DragGesture()
                    .onChanged { v in
                        delta = min(80, max(-64, dragStart - Double(v.translation.height)))
                        SharedStore.keyboardHeightDelta = delta
                    }
                    .onEnded { _ in
                        dragStart = delta
                        AudioSessionManager.shared.publishKeyboardHeight()
                    })
                .onAppear { dragStart = delta }
            // Keyboard preview mirroring the real layout, incl.
            // the permanent numbers row and Arabic bottom row.
            VStack(spacing: 8) {
                previewRow(["١","٢","٣","٤","٥","٦","٧","٨","٩","٠"], height: numH)
                previewRow(["ض","ص","ث","ق","ف","غ","ع","ه","خ","ح","ج"], height: rowH)
                previewRow(["ش","س","ي","ب","ل","ا","ت","ن","م","ك","ة"], height: rowH)
                previewRow(["ء","ظ","ط","ذ","د","ز","ر","و","ى","⌫"], height: rowH)
                HStack(spacing: 6) {
                    previewKey("١٢٣", height: rowH + 2).frame(width: 52)
                    previewKey("EN", height: rowH + 2).frame(width: 44)
                    previewKey("HAMS", height: rowH + 2)
                    previewKey("◌ً", height: rowH + 2).frame(width: 44)
                    previewKey("⏎", height: rowH + 2).frame(width: 72)
                }
            }
            .padding(8)
            .background(Color(.systemGray5))
            .cornerRadius(18)
            Text(delta == 0 ? "Standard height"
                 : delta > 0 ? "\(Int(delta)) pt taller than standard"
                 : "\(Int(-delta)) pt shorter than standard")
                .font(.footnote).foregroundColor(.secondary)
            Button("Reset to standard height") {
                delta = 0; dragStart = 0
                SharedStore.keyboardHeightDelta = 0
                AudioSessionManager.shared.publishKeyboardHeight()
            }
            Spacer()
        }
        .padding()
        .navigationTitle("Keyboard size")
    }

    private func previewRow(_ keys: [String], height: CGFloat) -> some View {
        HStack(spacing: 5) {
            ForEach(keys, id: \.self) { previewKey($0, height: height) }
        }
    }
    private func previewKey(_ title: String, height: CGFloat) -> some View {
        Text(title)
            .font(.system(size: 17))
            .frame(maxWidth: .infinity, minHeight: height)
            .background(Color(.systemBackground))
            .cornerRadius(8)
    }
}
