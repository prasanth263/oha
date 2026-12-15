import AVFoundation
import AppKit
import ApplicationServices
import SwiftUI

/// State shown in the setup window. Refreshed once a second while the window is open.
@MainActor
final class SetupModel: ObservableObject {
    enum Role { case read, dictation }

    @Published var accessibility = false
    @Published var microphone = AVAuthorizationStatus.notDetermined
    @Published var voiceState = LoadState.waiting
    @Published var speechState = LoadState.waiting
    @Published var voiceMB = 0.0
    @Published var speechMB = 0.0
    @Published var readKey = Settings.readKey
    @Published var dictationKey = Settings.dictationKey
    @Published var dictationOn = Settings.dictationOn
    @Published var claudeOn = Settings.announceOn
    @Published var claudeFound = ClaudeHook.claudeCodeFound
    @Published var summaryState = LoadState.waiting
    @Published var summaryMB = 0.0
    @Published var recording: Role?
    @Published var recordingHint: String?
    @Published var otherApps: [String] = []
    @Published var macDictation = false
    @Published var scratch = ""
    /// Result of the last dictation: a clash caught live, or the outcome of the try-it check.
    @Published var clash: String?
    @Published var tryResult: String?
    var windowIsKey = false

    /// Oha stayed silent because another program was recording on the same key.
    func clashDetected(with app: String) {
        clash = "\(app) started dictating on \(dictationKey.label) at the same moment, so Oha stayed silent to avoid typing your words twice. Change the key above, or quit \(app)."
        tryResult = nil
    }

    /// Oha is about to type `text`. If the try-it box ends up with more than that, something else typed too.
    func willType(_ text: String) {
        guard windowIsKey else { return }
        let before = scratch.count
        clash = nil
        tryResult = nil
        for delay in [1.2, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.clash == nil else { return }
                let added = self.scratch.count - before
                if added >= text.count + min(text.count, 6) {
                    self.tryResult = nil
                    self.clash = "Your words were typed more than once, so another app is dictating on \(self.dictationKey.label) too. Change the key above, or quit the other app."
                } else if added > 0 {
                    self.tryResult = "Typed once. No other app reacted to \(self.dictationKey.label)."
                }
            }
        }
    }

    /// Approximate download sizes, used only to draw progress.
    static let voiceTotalMB = 770.0
    static let speechTotalMB = 450.0

    var onShortcutsChanged: (() -> Void)?
    var onDictationToggled: ((Bool) -> Void)?
    var onRecording: ((Bool) -> Void)?
    var onClaudeToggled: ((Bool) -> Void)?
    var onDone: (() -> Void)?

    func set(_ key: ModKey, for role: Role) {
        if role == .dictation { clash = nil; tryResult = nil }
        let other = role == .read ? dictationKey : readKey
        guard !key.overlaps(other) else {
            recordingHint = "\(key.label) is already used for \(role == .read ? "dictation" : "reading"). Pick another key."
            return
        }
        if role == .read {
            readKey = key
            Settings.readKey = key
        } else {
            dictationKey = key
            Settings.dictationKey = key
        }
        stopRecording()
        onShortcutsChanged?()
    }

    func startRecording(_ role: Role) {
        recordingHint = nil
        recording = role
        onRecording?(true)
    }

    func stopRecording() {
        recording = nil
        recordingHint = nil
        onRecording?(false)
    }

    func toggleDictation(_ on: Bool) {
        dictationOn = on
        Settings.dictationOn = on
        onDictationToggled?(on)
    }
}

private struct SetupView: View {
    @ObservedObject var model: SetupModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Oha").font(.title2.weight(.semibold))
                    Text("Read selected text aloud and type with your voice. Everything runs on this Mac.")
                        .foregroundStyle(.secondary)
                }
            }

            section("1", "Permissions") {
                row("Accessibility", "Lets Oha notice your shortcut keys and read selected text.",
                    done: model.accessibility) {
                    Button("Open Settings") { open("Privacy_Accessibility") }
                }
                if model.dictationOn {
                    row("Microphone", "Used only while you hold the dictation key.",
                        done: model.microphone == .authorized) {
                        if model.microphone == .notDetermined {
                            Button("Allow") { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
                        } else {
                            Button("Open Settings") { open("Privacy_Microphone") }
                        }
                    }
                }
            }

            section("2", "Voice models") {
                modelRow("Reading voice", state: model.voiceState, mb: model.voiceMB, total: SetupModel.voiceTotalMB)
                if model.dictationOn {
                    modelRow("Speech recognition", state: model.speechState, mb: model.speechMB, total: SetupModel.speechTotalMB)
                }
                Text("Downloaded once, then Oha works offline.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            section("3", "Shortcuts") {
                keyRow("Read aloud", "Tap to read or pause, double-tap to stop, hold to restart.",
                       key: model.readKey, role: .read)
                Toggle("Dictation", isOn: Binding(get: { model.dictationOn }, set: { model.toggleDictation($0) }))
                    .toggleStyle(.switch)
                if model.dictationOn {
                    keyRow("Dictate", "Hold to talk, or double-tap to keep listening.",
                           key: model.dictationKey, role: .dictation)
                }
                if let clash = model.clash {
                    Label(clash, systemImage: "exclamationmark.octagon.fill")
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let hint = model.recordingHint {
                    Label(hint, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                }
                ForEach(warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            section("4", "Claude Code") {
                Toggle("Read Claude Code replies aloud", isOn: Binding(
                    get: { model.claudeOn }, set: { model.onClaudeToggled?($0) }))
                    .toggleStyle(.switch)
                    .disabled(!model.claudeFound)
                if model.claudeOn {
                    modelRow("Summary model", state: model.summaryState, mb: model.summaryMB, total: 2_497)
                }
                Text(model.claudeFound
                     ? "When Claude Code finishes a reply, Oha says the short version: what was done, what failed, and what it needs from you. Turning this on adds one hook to Claude Code's settings and downloads a 2.5 GB model; turning it off removes the hook."
                     : "Claude Code was not found on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            section("5", "Try it") {
                Text("Select this sentence, then tap \(model.readKey.label) to hear it.")
                    .textSelection(.enabled)
                if model.dictationOn {
                    TextField("Click here, hold \(model.dictationKey.label) and say something", text: $model.scratch)
                        .textFieldStyle(.roundedBorder)
                    if let result = model.tryResult {
                        Label(result, systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                    } else if model.clash != nil {
                        Label("See the warning under Shortcuts.", systemImage: "exclamationmark.octagon.fill")
                            .font(.caption).foregroundStyle(.red)
                    }
                }
            }

            HStack {
                Text("Reopen this window any time from the Oha menu.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { model.onDone?() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 540)
    }

    private var warnings: [String] {
        var out: [String] = []
        if model.dictationOn, model.clash == nil, !model.otherApps.isEmpty {
            let names = model.otherApps.joined(separator: ", ")
            out.append("\(names) is open. If it also uses \(model.dictationKey.label), Oha will stay silent whenever it dictates. Use the box below to check.")
        }
        if model.macDictation {
            out.append("macOS Dictation is on. Check its shortcut in System Settings → Keyboard so it doesn't share a key with Oha.")
        }
        if model.readKey.label == "fn" || model.dictationKey.label == "fn" {
            out.append("macOS also uses fn (emoji, input source or Dictation). Check System Settings → Keyboard.")
        }
        out.append("If another app starts dictating on the same key, Oha stays silent for that press and tells you, so your words are not typed twice.")
        return out
    }

    private func section<Content: View>(_ number: String, _ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(number).font(.caption.weight(.bold)).foregroundStyle(.white)
                    .frame(width: 18, height: 18).background(Circle().fill(Color.accentColor))
                Text(title).font(.headline)
            }
            VStack(alignment: .leading, spacing: 10) { content() }.padding(.leading, 26)
        }
    }

    private func row<Action: View>(_ title: String, _ detail: String, done: Bool,
                                   @ViewBuilder action: () -> Action) -> some View {
        HStack {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !done { action() }
        }
    }

    private func modelRow(_ title: String, state: LoadState, mb: Double, total: Double) -> some View {
        HStack {
            Image(systemName: state == .ready ? "checkmark.circle.fill" : state == .failed ? "xmark.circle.fill" : "arrow.down.circle")
                .foregroundStyle(state == .ready ? Color.green : state == .failed ? Color.red : Color.secondary)
            Text(title)
            Spacer()
            switch state {
            case .ready:
                Text("Ready").foregroundStyle(.secondary)
            case .failed:
                Text("Couldn't load. Check your connection and reopen Oha.").font(.caption).foregroundStyle(.red)
            case .waiting, .loading:
                if mb >= total * 0.98 {
                    Text("Preparing…").font(.caption).foregroundStyle(.secondary)
                    ProgressView().controlSize(.small)
                } else {
                    Text("\(Int(mb)) of about \(Int(total)) MB").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    ProgressView(value: min(mb / total, 1)).frame(width: 120)
                }
            }
        }
    }

    private func keyRow(_ title: String, _ detail: String, key: ModKey, role: SetupModel.Role) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if model.recording == role {
                Text("Press a modifier key…").font(.callout).foregroundStyle(.secondary)
                Button("Cancel") { model.stopRecording() }
            } else {
                Text(key.label).font(.callout.weight(.medium))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15)))
                Button("Change") { model.startRecording(role) }
            }
        }
    }

    private func open(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
}

/// Owns the setup window and keeps its model current.
@MainActor
final class SetupWindow: NSObject, NSWindowDelegate {
    let model = SetupModel()
    private var window: NSWindow?
    private var timer: Timer?
    private var keyMonitor: Any?
    private let refreshStates: (SetupModel) -> Void

    init(refreshStates: @escaping (SetupModel) -> Void) {
        self.refreshStates = refreshStates
        super.init()
        model.onDone = { [weak self] in self?.window?.close() }
    }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: SetupView(model: model))
            let window = NSWindow(contentViewController: host)
            window.title = "Oha Setup"
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        refresh()
        model.windowIsKey = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // While recording a shortcut, the next modifier key pressed in this window becomes the key.
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
                guard let self, let role = self.model.recording else { return event }
                if event.type == .keyDown {
                    if event.keyCode == 53 { self.model.stopRecording() }
                    return nil
                }
                let pressed = !event.modifierFlags.intersection([.command, .option, .control, .function]).isEmpty
                if pressed {
                    if let key = ModKey(recorded: Int64(event.keyCode)) {
                        self.model.set(key, for: role)
                    } else {
                        self.model.recordingHint = "That key can't be used on its own. Try Command, Option, Control or fn."
                    }
                }
                return event
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) { model.windowIsKey = true }
    func windowDidResignKey(_ notification: Notification) { model.windowIsKey = false }

    func windowWillClose(_ notification: Notification) {
        model.windowIsKey = false
        timer?.invalidate()
        timer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if model.recording != nil { model.stopRecording() }
        Settings.setupDone = true
    }

    private func refresh() {
        model.accessibility = AXIsProcessTrusted()
        model.microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        model.otherApps = Conflicts.runningDictationApps()
        model.macDictation = Conflicts.macDictationEnabled
        refreshStates(model)
        guard model.voiceState != .ready || model.speechState != .ready else { return }
        Task.detached(priority: .utility) { [model] in
            let home = FileManager.default.homeDirectoryForCurrentUser
            let voice = Self.megabytes(in: home.appendingPathComponent(".cache/fluidaudio"))
            let speech = Self.megabytes(in: home.appendingPathComponent("Library/Application Support/FluidAudio"))
            await MainActor.run {
                model.voiceMB = voice
                model.speechMB = speech
            }
        }
    }

    private nonisolated static func megabytes(in directory: URL) -> Double {
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var bytes = 0
        for case let file as URL in files {
            bytes += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return Double(bytes) / 1_048_576
    }
}
