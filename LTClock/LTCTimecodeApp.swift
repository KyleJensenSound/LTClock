import SwiftUI

@main
struct LTCTimecodeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appDelegate.audioManager)
        }
        .windowResizability(.contentSize)
    }
}
