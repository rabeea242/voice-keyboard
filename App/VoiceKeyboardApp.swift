import SwiftUI
import UIKit

/// Captures `sourceApplication` for keyboard activations. SwiftUI's
/// onOpenURL does not provide it. Since iOS 13 it is often nil for
/// third-party apps, but when present it is the ONLY legitimate
/// origin signal — logged in Diagnostics either way, never guessed.
final class AppDelegate: NSObject, UIApplicationDelegate {
    // No auto-activation here: launch must do nothing heavy.
    // ContentView schedules it delayed, after the UI is up.

    func application(_ app: UIApplication,
                     open url: URL,
                     options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        let source = options[.sourceApplication] as? String
        let signals = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "signals" })?.value
        let audio = AudioSessionManager.shared
        if url.host == "dictate" {
            audio.handleKeyboardActivation(recordImmediately: true,
                                           sourceApplication: source,
                                           signals: signals)
        } else if url.host == "start" || url.host == "arm" {
            audio.handleKeyboardActivation(recordImmediately: false,
                                           sourceApplication: source,
                                           signals: signals)
        }
        return true
    }
}

@main
struct VoiceKeyboardApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var audio = AudioSessionManager.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                // Follow Apple system Light/Dark automatically;
                // all colours in ContentView are semantic.
                .preferredColorScheme(nil)
                .environmentObject(audio)
                .onOpenURL { url in
                    // Fallback if the delegate path did not fire.
                    // Origin unknown here: never guess a return app.
                    if url.host == "dictate" || url.host == "start" || url.host == "arm" {
                        let signals = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                            .queryItems?.first(where: { $0.name == "signals" })?.value
                        audio.handleKeyboardActivation(
                            recordImmediately: url.host == "dictate",
                            sourceApplication: nil,
                            signals: signals)
                    }
                }
        }
    }
}
