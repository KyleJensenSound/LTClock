import Cocoa
import Combine

/// Owns the menu-bar (status bar) icon and its dropdown: open window, start/stop LTC,
/// pick a frame rate, and quit.
final class StatusBarController {
    private let statusItem: NSStatusItem
    private let audioManager: AudioOutputManager
    private var cancellables = Set<AnyCancellable>()

    private let startStopItem = NSMenuItem()
    private var formatItems: [SMPTEFormat: NSMenuItem] = [:]

    init(audioManager: AudioOutputManager) {
        self.audioManager = audioManager
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "clock.badge.exclamationmark", accessibilityDescription: "LTC Timecode")
        }

        statusItem.menu = buildMenu()
        observeManager()
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        let openItem = NSMenuItem(title: "Open LTC Timecode", action: #selector(openApp), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        menu.addItem(NSMenuItem.separator())

        startStopItem.title = "Start LTC"
        startStopItem.action = #selector(toggleLTC)
        startStopItem.target = self
        menu.addItem(startStopItem)

        menu.addItem(NSMenuItem.separator())

        let frameRateHeader = NSMenuItem(title: "Frame Rate", action: nil, keyEquivalent: "")
        frameRateHeader.isEnabled = false
        menu.addItem(frameRateHeader)

        for fmt in SMPTEFormat.allCases {
            let item = NSMenuItem(title: fmt.rawValue, action: #selector(selectFormat(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = fmt
            item.state = (audioManager.format == fmt) ? .on : .off
            menu.addItem(item)
            formatItems[fmt] = item
        }

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    private func observeManager() {
        audioManager.$isRunning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] running in
                self?.startStopItem.title = running ? "Stop LTC" : "Start LTC"
            }
            .store(in: &cancellables)

        audioManager.$format
            .receive(on: DispatchQueue.main)
            .sink { [weak self] fmt in
                guard let self = self else { return }
                for (key, item) in self.formatItems {
                    item.state = (key == fmt) ? .on : .off
                }
            }
            .store(in: &cancellables)
    }

    @objc private func openApp() {
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func toggleLTC() {
        if audioManager.isRunning {
            audioManager.stop()
        } else {
            audioManager.start()
        }
    }

    @objc private func selectFormat(_ sender: NSMenuItem) {
        guard let fmt = sender.representedObject as? SMPTEFormat else { return }
        audioManager.format = fmt
        if !fmt.supportsDropFrame {
            audioManager.dropFrame = false
        }
        audioManager.updateLiveFormat()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
