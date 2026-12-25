import SwiftUI

@main
struct VoiceKeyboardApp: App {
    @StateObject private var audio = AudioSessionManager.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(audio)
                .onOpenURL { url in
                    // voicekeyboard://dictate — mic tap in the keyboard when
                    // no session is live: activate + start recording here,
                    // then auto-return to WhatsApp; the user speaks and
                    // stops there, and (default) the session then closes.
                    // voicekeyboard://start|arm — activate only, return.
                    if url.host == "dictate" {
                        audio.armSession(returnToWhatsApp: true, recordImmediately: true)
                    } else if url.host == "start" || url.host == "arm" {
                        audio.armSession(returnToWhatsApp: true)
                    }
                }
        }
    }
}
