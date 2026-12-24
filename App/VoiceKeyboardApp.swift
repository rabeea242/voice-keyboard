import SwiftUI

@main
struct VoiceKeyboardApp: App {
    @StateObject private var audio = AudioSessionManager.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(audio)
                .onOpenURL { url in
                    // voicekeyboard://start — first mic tap from the keyboard.
                    if url.host == "start" {
                        audio.armSession(recordImmediately: true)
                    } else if url.host == "arm" {
                        audio.armSession(recordImmediately: false)
                    }
                }
        }
    }
}
