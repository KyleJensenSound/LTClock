import Cocoa
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let audioManager = AudioOutputManager()
    private var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusBarController = StatusBarController(audioManager: audioManager)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep running via the menu-bar item even if the window is closed.
        false
    }
}
