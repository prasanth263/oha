import AppKit
import ApplicationServices
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let reader = Reader()
    private let hotKey = HotKey()
    private let pill = Pill()
    private var statusItem: NSStatusItem!
    private var permissionTimer: Timer?

    private let voices: [(id: String, name: String)] = [
        ("af_heart", "Heart (US, female)"), ("af_bella", "Bella (US, female)"),
        ("af_nicole", "Nicole (US, female)"), ("af_sarah", "Sarah (US, female)"),
        ("am_michael", "Michael (US, male)"), ("am_fenrir", "Fenrir (US, male)"),
        ("am_puck", "Puck (US, male)"), ("bf_emma", "Emma (UK, female)"),
        ("bm_george", "George (UK, male)"), ("bm_fable", "Fable (UK, male)"),
    ]
    private let speeds: [Float] = [0.85, 1.0, 1.15, 1.3, 1.5]

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        refresh()

        reader.onChange = { [weak self] in self?.refresh() }
        reader.onError = { [weak self] message in
            self?.pill.show(message, symbol: "exclamationmark.triangle", autoHide: 2)
        }
        hotKey.onTap = { [weak self] in self?.tapped() }
        hotKey.onDoubleTap = { [weak self] in self?.reader.stop() }
        hotKey.onHold = { [weak self] in self?.reader.restart() }

        Log.write("launched; accessibility trusted: \(AXIsProcessTrusted())")
        ensurePermission(prompt: true)
        reader.warmUp()
        // Developer self-test: OHA_SAY="some text" speaks it shortly after launch.
        if let text = ProcessInfo.processInfo.environment["OHA_SAY"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.reader.speak(text) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 9) { [weak self] in self?.reader.speak(text) }
        }
    }

    // MARK: Gestures

    private func tapped() {
        switch reader.phase {
        case .speaking, .paused:
            // New text selected: switch to it. Same or no selection: pause or continue.
            if let selected = Selection.viaAccessibility(), selected != reader.currentText {
                reader.speak(selected)
            } else if reader.phase == .speaking {
                reader.pause()
            } else {
                reader.resume()
            }
        case .idle:
            Task {
                var selected = Selection.viaAccessibility()
                Log.write("selection via accessibility: \(selected?.count ?? 0) chars")
                if selected == nil {
                    selected = await Selection.viaCopy()
                    Log.write("selection via copy: \(selected?.count ?? 0) chars")
                }
                if let selected {
                    reader.speak(selected)
                } else {
                    pill.show("No text selected", symbol: "text.cursor", autoHide: 1.5)
                }
            }
        }
    }

    // MARK: Status

    private func refresh() {
        let symbol: String
        switch reader.phase {
        case .idle:
            symbol = "waveform"
            pill.hide()
        case .speaking where reader.preparing:
            symbol = "waveform"
            pill.show("Preparing…", symbol: "ellipsis", animating: true)
        case .speaking:
            symbol = "speaker.wave.2.fill"
            pill.show("Reading", symbol: "waveform", animating: true)
        case .paused:
            symbol = "pause.fill"
            pill.show("Paused", symbol: "pause.fill")
        }
        let image = reader.phase == .idle
            ? Self.markImage
            : NSImage(systemSymbolName: symbol, accessibilityDescription: "Oha read aloud")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    /// The Oha mark for the menu bar: a small waveform whose centre bar is a text cursor.
    private static let markImage: NSImage? = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setFill()
            func pill(_ x: CGFloat, _ width: CGFloat, _ height: CGFloat) {
                let rect = NSRect(x: x - width / 2, y: 9 - height / 2, width: width, height: height)
                NSBezierPath(roundedRect: rect, xRadius: width / 2, yRadius: width / 2).fill()
            }
            pill(2.5, 1.6, 4)
            pill(5.6, 1.6, 8.5)
            pill(12.4, 1.6, 7)
            pill(15.5, 1.6, 3.4)
            pill(9, 1.4, 14)
            for y in [2.0, 14.6] as [CGFloat] {
                NSBezierPath(roundedRect: NSRect(x: 6.9, y: y, width: 4.2, height: 1.4), xRadius: 0.7, yRadius: 0.7).fill()
            }
            return true
        }
        image.accessibilityDescription = "Oha read aloud"
        return image
    }()

    // MARK: Permission

    private func ensurePermission(prompt: Bool) {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        if AXIsProcessTrustedWithOptions(options), hotKey.install() {
            permissionTimer?.invalidate()
            permissionTimer = nil
            return
        }
        guard permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.ensurePermission(prompt: false) }
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if !hotKey.isInstalled {
            menu.addItem(item("Grant Accessibility Access…", #selector(openAccessibilitySettings)))
            menu.addItem(.separator())
        }
        switch reader.phase {
        case .idle:
            let hint = NSMenuItem(title: "Select text, then tap right ⌘", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        case .speaking:
            menu.addItem(item("Pause", #selector(pauseOrResume)))
            menu.addItem(item("Stop", #selector(stopReading)))
        case .paused:
            menu.addItem(item("Continue", #selector(pauseOrResume)))
            menu.addItem(item("Stop", #selector(stopReading)))
        }
        if reader.currentText != nil {
            menu.addItem(item("Read Again from Start", #selector(restartReading)))
        }
        menu.addItem(.separator())

        let voiceMenu = NSMenu()
        for (index, voice) in voices.enumerated() {
            let entry = item(voice.name, #selector(pickVoice(_:)))
            entry.tag = index
            entry.state = voice.id == reader.voice ? .on : .off
            voiceMenu.addItem(entry)
        }
        let voiceItem = NSMenuItem(title: "Voice", action: nil, keyEquivalent: "")
        voiceItem.submenu = voiceMenu
        menu.addItem(voiceItem)

        let speedMenu = NSMenu()
        for (index, speed) in speeds.enumerated() {
            let entry = item(speed == 1.0 ? "Normal" : String(format: "%.2g×", speed), #selector(pickSpeed(_:)))
            entry.tag = index
            entry.state = abs(speed - reader.speed) < 0.01 ? .on : .off
            speedMenu.addItem(entry)
        }
        let speedItem = NSMenuItem(title: "Speed", action: nil, keyEquivalent: "")
        speedItem.submenu = speedMenu
        menu.addItem(speedItem)

        let memory = item("Free Memory When Idle (slower start)", #selector(toggleFreeMemory))
        memory.state = reader.freeMemoryWhenIdle ? .on : .off
        menu.addItem(memory)

        let login = item("Open at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())

        let help = NSMenuItem(title: "Tap: read / pause   Double-tap: stop   Hold: restart", action: nil, keyEquivalent: "")
        help.isEnabled = false
        menu.addItem(help)
        menu.addItem(NSMenuItem(title: "Quit Oha", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        return entry
    }

    @objc private func pauseOrResume() {
        if reader.phase == .speaking { reader.pause() } else { reader.resume() }
    }
    @objc private func stopReading() { reader.stop() }
    @objc private func restartReading() { reader.restart() }
    @objc private func pickVoice(_ sender: NSMenuItem) {
        reader.voice = voices[sender.tag].id
        if reader.phase != .idle { reader.restart() }
    }
    @objc private func pickSpeed(_ sender: NSMenuItem) {
        reader.speed = speeds[sender.tag]
        if reader.phase != .idle { reader.restart() }
    }
    @objc private func toggleFreeMemory() { reader.freeMemoryWhenIdle.toggle() }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            pill.show("Couldn't change login setting", symbol: "exclamationmark.triangle", autoHide: 2)
        }
    }
    @objc private func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
