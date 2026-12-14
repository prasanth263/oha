import AppKit
import AVFoundation
import ApplicationServices
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let reader = Reader()
    private let dictation = Dictation()
    private lazy var setup = SetupWindow { [weak self] model in
        guard let self else { return }
        model.voiceState = self.reader.loadState
        model.speechState = self.dictation.loadState
    }
    private var listeningPillTimer: Timer?
    private var dictationLocked = false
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

        dictation.onChange = { [weak self] in self?.refresh() }
        dictation.onNotice = { [weak self] message in
            self?.pill.show(message, symbol: "mic.slash", autoHide: 2)
        }
        dictation.onClash = { [weak self] app in
            self?.pill.show("\(app) is dictating on this key too", symbol: "exclamationmark.triangle", autoHide: 3)
            self?.setup.model.clashDetected(with: app)
        }
        dictation.onWillType = { [weak self] text in self?.setup.model.willType(text) }
        hotKey.dictationEnabled = { Settings.dictationOn }
        hotKey.onDictationStart = { [weak self] in self?.dictationStarted() }
        hotKey.onDictationLock = { [weak self] in
            self?.dictationLocked = true
            self?.refresh()
        }
        hotKey.onDictationFinish = { [weak self] in self?.dictation.finish() }
        hotKey.onDictationCancel = { [weak self] in self?.dictation.cancel() }

        installEditMenu()
        setup.model.onShortcutsChanged = { [weak self] in
            self?.hotKey.readKey = Settings.readKey
            self?.hotKey.dictationKey = Settings.dictationKey
        }
        setup.model.onRecording = { [weak self] recording in self?.hotKey.suspended = recording }
        setup.model.onDictationToggled = { [weak self] on in if on { self?.dictation.warmUp() } }

        let trusted = AXIsProcessTrusted()
        Log.write("launched; accessibility trusted: \(trusted)")
        // First run, or permission missing: the setup window walks through it instead of bare system prompts.
        let showSetup = !Settings.setupDone || !trusted
        ensurePermission(prompt: false)
        reader.warmUp()
        if Settings.dictationOn { dictation.warmUp() }
        if showSetup { setup.show() }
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
                var selected = Selection.inOwnWindow() ?? Selection.viaAccessibility()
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

    // MARK: Dictation

    private func dictationStarted() {
        dictationLocked = false
        dictation.start()
        // Show the pill only once the press has lasted long enough to be a real dictation.
        listeningPillTimer?.invalidate()
        listeningPillTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.dictation.phase == .listening else { return }
                self.refresh()
            }
        }
    }

    // MARK: Status

    private func refresh() {
        switch dictation.phase {
        case .listening:
            if reader.phase == .speaking { reader.pause() }
            if dictationLocked {
                pill.show("Listening · tap \(Settings.dictationKey.label) to finish", symbol: "mic.fill", animating: true)
            } else if listeningPillTimer?.isValid == false {
                pill.show("Listening", symbol: "mic.fill", animating: true)
            }
            return
        case .transcribing:
            pill.show("Transcribing…", symbol: "ellipsis", animating: true)
            return
        case .idle:
            listeningPillTimer?.invalidate()
        }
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
            menu.addItem(item("Finish Setup…", #selector(openSetup)))
            menu.addItem(.separator())
        }
        switch reader.phase {
        case .idle:
            let hint = NSMenuItem(title: "Select text, then tap \(Settings.readKey.label)", action: nil, keyEquivalent: "")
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

        let dictate = item("Dictation (hold \(Settings.dictationKey.label) to talk)", #selector(toggleDictation))
        dictate.state = Settings.dictationOn ? .on : .off
        menu.addItem(dictate)
        let others = Conflicts.runningDictationApps()
        if Settings.dictationOn && !others.isEmpty {
            let note = NSMenuItem(title: "   \(others.joined(separator: ", ")) may use the same key", action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
        }
        menu.addItem(item("Setup and Shortcuts…", #selector(openSetup)))

        let memory = item("Free Memory When Idle (slower start)", #selector(toggleFreeMemory))
        memory.state = reader.freeMemoryWhenIdle ? .on : .off
        menu.addItem(memory)

        let login = item("Open at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())

        let help = NSMenuItem(title: "\(Settings.readKey.label)  tap: read / pause   double-tap: stop   hold: restart", action: nil, keyEquivalent: "")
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
    @objc private func toggleDictation() {
        Settings.dictationOn.toggle()
        setup.model.dictationOn = Settings.dictationOn
        if Settings.dictationOn { dictation.warmUp() }
    }
    @objc private func openSetup() { setup.show() }

    /// Menu-bar apps have no menu bar of their own, but text fields still need
    /// Edit commands for Cmd+C and Cmd+V to work (used by the setup window).
    private func installEditMenu() {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        let main = NSMenu()
        main.addItem(NSMenuItem(title: "Oha", action: nil, keyEquivalent: ""))
        main.addItem(editItem)
        NSApp.mainMenu = main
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
