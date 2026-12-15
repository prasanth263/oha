import AppKit
import AVFoundation
import ApplicationServices
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let reader = Reader()
    private let dictation = Dictation()
    private let summarizer = Summarizer()
    private var summarising = false
    /// A summary ready to be spoken once the person stops dictating or listening.
    private var pendingSpoken: (text: String, at: Date)?
    /// The reader is speaking something the person did not ask for by key press.
    private var speakingAnnouncement = false
    private var pausedForMic = false
    private var courtesyTimer: Timer?
    private var memoryPressure: DispatchSourceMemoryPressure?
    /// The selection behind the summary being read, so a second tap pauses instead of starting over.
    private var summarisedSelection: String?
    private lazy var setup = SetupWindow { [weak self] model in
        guard let self else { return }
        model.voiceState = self.reader.loadState
        model.speechState = self.dictation.loadState
        model.summaryState = self.summarizer.loadState
        model.summaryMB = Double(self.summarizer.downloadedMB)
        model.claudeFound = ClaudeHook.claudeCodeFound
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

        reader.onChange = { [weak self] in
            self?.refresh()
            self?.announcePending()
        }
        reader.onError = { [weak self] message in
            self?.pill.show(message, symbol: "exclamationmark.triangle", autoHide: 2)
        }
        hotKey.onTap = { [weak self] in self?.tapped() }
        hotKey.onDoubleTap = { [weak self] in
            self?.pendingSpoken = nil
            self?.speakingAnnouncement = false
            self?.reader.stop()
        }
        hotKey.onHold = { [weak self] in self?.reader.restart() }

        dictation.onChange = { [weak self] in
            self?.refresh()
            self?.announcePending()
        }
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
        setup.model.onClaudeToggled = { [weak self] on in self?.setClaude(on) }
        watchMemoryPressure()
        Announce.listen { [weak self] message in self?.announce(message) }
        if Settings.summariseSelections { summarizer.prepare() }
        if Settings.announceOn {
            summarizer.prepare()
            // The hook names this copy of the app; fix it if another copy was used last.
            if ClaudeHook.needsRepair { try? ClaudeHook.install() }
        }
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.read(text) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        summarizer.shutDown()
    }

    /// Gives memory back when macOS says the Mac is running short.
    private func watchMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let event = source?.data else { return }
            MainActor.assumeIsolated {
                self.summarizer.unload()
                if event.contains(.critical) { self.reader.unloadIfIdle() }
            }
        }
        source.activate()
        memoryPressure = source
    }

    // MARK: Gestures

    private func tapped() {
        switch reader.phase {
        case .speaking, .paused:
            // New text selected: switch to it. Same or no selection: pause or continue.
            if let selected = Selection.viaAccessibility(),
               selected != reader.currentText, selected != summarisedSelection {
                read(selected)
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
                    read(selected)
                } else {
                    pill.show("No text selected", symbol: "text.cursor", autoHide: 1.5)
                }
            }
        }
    }

    /// Reads a selection: as it is, or as a summary when it is long and the option is on.
    private func read(_ selected: String) {
        summarisedSelection = nil
        speakingAnnouncement = false   // asked for by key press: never held back for the microphone
        let text = TextPrep.clean(selected)
        guard Settings.summariseSelections, text.count > Settings.longSelection, !summarising else {
            reader.speak(selected)
            return
        }
        reader.stop()
        summarising = true
        refresh()
        Task {
            let spoken = try? await summarizer.summarise(text, style: .selection)
            summarising = false
            if let spoken, ProcessInfo.processInfo.environment["OHA_LOG_SUMMARY"] != nil {
                Log.write("summary text: \(spoken)")
            }
            if spoken != nil { summarisedSelection = selected }
            // If the summary fails, reading the whole thing is better than silence.
            reader.speak(spoken ?? selected)
            refresh()
        }
    }

    // MARK: Spoken summaries

    /// True while speaking unasked would interrupt: a reading, a summary in progress, Oha's own
    /// dictation, or any other app using the microphone (another dictation tool, or a call).
    private var busyForAnnouncement: Bool {
        reader.phase != .idle || dictation.phase != .idle || summarising || !MicWatch.processesRecording().isEmpty
    }

    /// Another program finished something and handed over its text.
    private func announce(_ message: Announce.Message) {
        guard Settings.announceOn else { return }
        // Only the session being worked in speaks; sessions finishing in the background stay quiet.
        if let transcript = message.transcript, !ClaudeSessions.isCurrent(transcript: transcript) {
            Log.write("announce from \(message.source): background session, not spoken")
            return
        }
        let text = TextPrep.clean(message.text)
        guard !text.isEmpty else { return }
        // Short replies are already the short version.
        guard text.count > 400 else {
            deliver(text, source: message.source)
            return
        }
        Log.write("announce from \(message.source): \(text.count) chars")
        // Summarising makes no sound, so it can run while the person is still talking.
        Task {
            let spoken = try? await summarizer.summarise(text)
            if let spoken, ProcessInfo.processInfo.environment["OHA_LOG_SUMMARY"] != nil {
                Log.write("summary text: \(spoken)")   // developer aid; the log normally holds no text
            }
            guard let spoken else {
                Log.write("summary failed")
                return
            }
            deliver(spoken, source: message.source)
        }
    }

    /// Speaks now if that interrupts nothing; otherwise holds the newest text until it is quiet.
    private func deliver(_ spoken: String, source: String) {
        if busyForAnnouncement {
            Log.write("announce from \(source): held until dictation or reading ends")
            pendingSpoken = (spoken, Date())
            startCourtesyTimer()
        } else {
            speakingAnnouncement = true
            reader.speak(spoken)
            startCourtesyTimer()
        }
    }

    private func announcePending() {
        guard let pending = pendingSpoken, !busyForAnnouncement else { return }
        pendingSpoken = nil
        // News from a long call ago is no longer news.
        guard Date().timeIntervalSince(pending.at) < 600 else { return }
        speakingAnnouncement = true
        reader.speak(pending.text)
    }

    /// While a summary is waiting or being spoken, watches the microphone twice a second:
    /// starts the waiting summary once it is quiet, and pauses a summary if dictation begins.
    private func startCourtesyTimer() {
        guard courtesyTimer == nil else { return }
        courtesyTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.courtesyTick() }
        }
    }

    private func courtesyTick() {
        let micBusy = dictation.phase != .idle || !MicWatch.processesRecording().isEmpty
        if speakingAnnouncement {
            if reader.phase == .speaking, micBusy {
                reader.pause()
                pausedForMic = true
            } else if reader.phase == .paused, pausedForMic, !micBusy {
                pausedForMic = false
                reader.resume()
            } else if reader.phase == .idle {
                speakingAnnouncement = false
                pausedForMic = false
            }
        }
        announcePending()
        if pendingSpoken == nil, !speakingAnnouncement {
            courtesyTimer?.invalidate()
            courtesyTimer = nil
        }
    }

    private func setClaude(_ on: Bool) {
        do {
            if on { try ClaudeHook.install() } else { try ClaudeHook.remove() }
        } catch {
            Log.write("claude code hook change failed: \(error)")
            pill.show("Couldn't change Claude Code settings", symbol: "exclamationmark.triangle", autoHide: 3)
            setup.model.claudeOn = Settings.announceOn
            return
        }
        Settings.announceOn = on
        setup.model.claudeOn = on
        if on { summarizer.prepare() } else if !Settings.summariseSelections { summarizer.unload() }
    }
    @objc private func toggleSummariseSelections() {
        Settings.summariseSelections.toggle()
        if Settings.summariseSelections { summarizer.prepare() } else if !Settings.announceOn { summarizer.unload() }
    }
    @objc private func toggleClaude() { setClaude(!Settings.announceOn) }

    // MARK: Dictation

    private func dictationStarted() {
        dictationLocked = false
        // Show the pill, and end any reading, only once the press has lasted long enough to be a
        // real dictation. Set before starting, because starting already refreshes the status.
        listeningPillTimer?.invalidate()
        listeningPillTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.dictation.phase == .listening else { return }
                self.refresh()
            }
        }
        dictation.start()
    }

    /// Once the person is really talking, whatever was being read is over; it does not come back afterwards.
    private func stopForDictation() {
        guard reader.phase != .idle else { return }
        pausedForMic = false
        speakingAnnouncement = false
        reader.stop()
    }

    // MARK: Status

    private func refresh() {
        switch dictation.phase {
        case .listening:
            if dictationLocked || listeningPillTimer?.isValid == false {
                stopForDictation()
            } else if reader.phase == .speaking {
                // Too early to tell dictation from a shortcut such as Option+arrow: go quiet now,
                // and carry on only if it turns out to be a shortcut.
                reader.pause()
                pausedForMic = true
                startCourtesyTimer()
                speakingAnnouncement = true
            }
            if dictationLocked {
                pill.show("Listening · tap \(Settings.dictationKey.label) to finish", symbol: "mic.fill", animating: true)
            } else if listeningPillTimer?.isValid == false {
                pill.show("Listening", symbol: "mic.fill", animating: true)
            }
            return
        case .transcribing:
            stopForDictation()
            pill.show("Transcribing…", symbol: "ellipsis", animating: true)
            return
        case .idle:
            listeningPillTimer?.invalidate()
        }
        let symbol: String
        switch reader.phase {
        case .idle:
            symbol = "waveform"
            if summarising {
                pill.show("Summarising…", symbol: "ellipsis", animating: true)
            } else {
                pill.hide()
            }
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
        let shorten = item("Summarise Long Selections", #selector(toggleSummariseSelections))
        shorten.state = Settings.summariseSelections ? .on : .off
        menu.addItem(shorten)
        if ClaudeHook.claudeCodeFound {
            let claude = item("Read Claude Code Replies Aloud", #selector(toggleClaude))
            claude.state = Settings.announceOn ? .on : .off
            menu.addItem(claude)
            if Settings.announceOn || Settings.summariseSelections, summarizer.loadState == .loading {
                let note = NSMenuItem(title: "   Downloading summary model: \(summarizer.downloadedMB) of 2,497 MB", action: nil, keyEquivalent: "")
                note.isEnabled = false
                menu.addItem(note)
            }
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

// Launched as `Oha --announce <source>`: hand the text to the running app and leave.
if Announce.runHelperIfRequested() { exit(0) }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
