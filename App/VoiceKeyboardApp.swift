import SwiftUI

@main
struct VoiceKeyboardApp: App {
    @StateObject private var audio = AudioSessionManager.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(audio)
                .onOpenURL { url in
                    // voicekeyboard://start — first mic tap from the keyboard:
                    // arm only (never record here), then return to WhatsApp
                    // so dictation happens inside WhatsApp.
                    if url.host == "start" || url.host == "arm" {
                        audio.armSession(returnToWhatsApp: true)
                    }
                }
        }
    }
}
