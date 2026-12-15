import AVFoundation
import CoreAudio
import AppKit
import FluidAudio

enum LoadState { case waiting, loading, ready, failed }

/// Voice to text: records the microphone while the key is held, transcribes
/// locally with Parakeet, and pastes the result at the cursor.
@MainActor
final class Dictation {
    enum Phase { case idle, listening, transcribing }
    private(set) var phase: Phase = .idle
    var onChange: (() -> Void)?
    var onNotice: ((String) -> Void)?
    private(set) var loadState: LoadState = .waiting

    private let recorder = Recorder()
    private var asr: AsrManager?
    private var loading: Task<AsrManager, Error>?
    private var pendingStart: DispatchWorkItem?
    private var micUsersBefore: [pid_t: String] = [:]
    /// Called with the other app's name when Oha stays silent to avoid typing twice.
    var onClash: ((String) -> Void)?
    /// Called with the text just before it is pasted.
    var onWillType: ((String) -> Void)?

    /// Loads the speech model in the background so the first dictation is quick.
    func warmUp() {
        Task(priority: .utility) { [weak self] in _ = try? await self?.loadedAsr() }
    }

    func start() {
        guard phase == .idle else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            return
        default:
            onNotice?("Allow microphone in System Settings")
            return
        }
        phase = .listening
        micUsersBefore = MicWatch.processesRecording()
        // A short delay before opening the microphone, so ordinary Option shortcuts
        // (Option+arrow and the like) never switch it on. It also gives another
        // dictation app on the same key time to show itself.
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.phase == .listening else { return }
            if let other = self.otherDictator() {
                self.standDown(for: other)
            } else {
                self.recorder.start()
            }
        }
        pendingStart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
        onChange?()
    }

    func cancel() {
        guard phase == .listening else { return }
        pendingStart?.cancel()
        recorder.stop { _, _ in }
        phase = .idle
        onChange?()
    }

    /// Another program that switched the microphone on after our key went down:
    /// almost certainly a second dictation app listening for the same key.
    private func otherDictator() -> String? {
        MicWatch.processesRecording()
            .filter { micUsersBefore[$0.key] == nil }
            .values.sorted().first
    }

    /// Stay silent for this press so the words are not typed twice.
    private func standDown(for other: String) {
        pendingStart?.cancel()
        recorder.stop { _, _ in }
        phase = .idle
        Log.write("dictation: stood down, \(other) is recording on the same key")
        onChange?()
        onClash?(other)
    }

    func finish() {
        guard phase == .listening else { return }
        if let other = otherDictator() {
            standDown(for: other)
            return
        }
        pendingStart?.cancel()
        phase = .transcribing
        onChange?()
        let finishedAt = CACurrentMediaTime()
        // Keep the microphone open a moment longer. People let go of the key while
        // the last word is still leaving their mouth, and the audio system hands
        // sound over in chunks that arrive a little late.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.tail) { [weak self] in
            guard let self else { return }
            self.recorder.stop { [weak self] samples, sampleRate in
                Task { @MainActor in
                    await self?.transcribe(samples, sampleRate: sampleRate, finishedAt: finishedAt)
                }
            }
        }
    }

    /// How long recording continues after the key is released.
    private static let tail = 0.35

    private func transcribe(_ samples: [Float], sampleRate: Double, finishedAt: Double) async {
        defer {
            phase = .idle
            onChange?()
        }
        let seconds = sampleRate > 0 ? Double(samples.count) / sampleRate : 0
        guard seconds >= 0.25 else {
            Log.write(String(format: "dictation: too short (%.2f s)", seconds))
            return
        }
        do {
            let asr = try await loadedAsr()
            var audio = try AudioConverter(sampleRate: 16_000).resample(samples, from: sampleRate)
            // The recogniser drops the final word when the audio stops dead,
            // so give it a stretch of silence to finish on.
            audio.append(contentsOf: [Float](repeating: 0, count: 12_800))
            var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
            let result = try await asr.transcribe(audio, decoderState: &state)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            Log.write(String(format: "dictation: %.1f s of audio, %d chars, typed after %.0f ms",
                             seconds, text.count, (CACurrentMediaTime() - finishedAt) * 1000))
            guard !text.isEmpty else {
                onNotice?("Didn't catch that")
                return
            }
            onWillType?(text)
            await Paste.insert(text)
        } catch {
            Log.write("dictation failed: \(error)")
            onNotice?("Couldn't transcribe")
        }
    }

    private func loadedAsr() async throws -> AsrManager {
        if let asr { return asr }
        if let loading { return try await loading.value }
        loadState = .loading
        let task = Task<AsrManager, Error> {
            let models = try await AsrModels.downloadAndLoad(version: .v2)   // English Parakeet
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            // One discarded pass over silence so the first real dictation is not the cold one.
            var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
            _ = try? await manager.transcribe([Float](repeating: 0, count: 16_000), decoderState: &state)
            return manager
        }
        loading = task
        defer { loading = nil }
        do {
            let manager = try await task.value
            asr = manager
            loadState = .ready
            return manager
        } catch {
            loadState = .failed
            Log.write("speech model failed to load: \(error)")
            throw error
        }
    }
}

/// Microphone capture. All engine work runs on its own queue so that starting the
/// audio device never delays key handling.
private final class Recorder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "oha.recorder")
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var samples: [Float] = []
    private var sampleRate = 0.0

    func start() {
        queue.async {
            self.teardown()
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                Log.write("dictation: no microphone input available")
                return
            }
            self.lock.lock()
            self.samples = []
            self.samples.reserveCapacity(Int(format.sampleRate) * 30)
            self.sampleRate = format.sampleRate
            self.lock.unlock()
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
                guard let self, let channel = buffer.floatChannelData?[0] else { return }
                let chunk = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
                self.lock.lock()
                self.samples.append(contentsOf: chunk)
                self.lock.unlock()
            }
            do {
                try engine.start()
                self.engine = engine
            } catch {
                input.removeTap(onBus: 0)
                Log.write("dictation: microphone failed to start: \(error)")
            }
        }
    }

    func stop(_ completion: @escaping @Sendable ([Float], Double) -> Void) {
        queue.async {
            self.teardown()
            self.lock.lock()
            let captured = self.samples
            let rate = self.sampleRate
            self.samples = []
            self.lock.unlock()
            completion(captured, rate)
        }
    }

    private func teardown() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }
}

/// Inserts text at the cursor of the frontmost app by pasting, then restores the clipboard.
enum Paste {
    @MainActor
    static func insert(_ text: String) async {
        let board = NSPasteboard.general
        let saved = Clipboard.snapshot(board)
        board.clearContents()
        board.setString(text, forType: .string)

        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: down)   // 9 = V
            event?.flags = .maskCommand
            event?.post(tap: .cgAnnotatedSessionEventTap)
        }
        try? await Task.sleep(for: .milliseconds(400))
        Clipboard.restore(saved, to: board)
    }
}

enum Clipboard {
    typealias Snapshot = [[(NSPasteboard.PasteboardType, Data)]]

    static func snapshot(_ board: NSPasteboard) -> Snapshot {
        (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
    }

    static func restore(_ snapshot: Snapshot, to board: NSPasteboard) {
        board.clearContents()
        let items = snapshot.map { entries -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in entries { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { board.writeObjects(items) }
    }
}

/// Asks macOS which programs currently have the microphone open.
enum MicWatch {
    /// Process id and display name of every other program recording right now.
    /// Apple's own background services are left out; they are never a rival dictation app.
    static func processesRecording() -> [pid_t: String] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [:] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [:] }

        var result: [pid_t: String] = [:]
        let me = getpid()
        for object in objects {
            guard number(object, kAudioProcessPropertyIsRunningInput) != 0 else { continue }
            let pid = pid_t(number(object, kAudioProcessPropertyPID))
            guard pid > 0, pid != me else { continue }
            var buffer = [CChar](repeating: 0, count: 4096)
            proc_pidpath(pid, &buffer, UInt32(buffer.count))
            let path = String(cString: buffer)
            if path.hasPrefix("/System/") || path.hasPrefix("/usr/") { continue }
            result[pid] = appName(pid: pid, path: path)
        }
        return result
    }

    private static func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : 0
    }

    /// "Hex" for /Applications/Hex.app/Contents/MacOS/hex, including helper processes inside the bundle.
    private static func appName(pid: pid_t, path: String) -> String {
        if let name = NSRunningApplication(processIdentifier: pid)?.localizedName { return name }
        if let bundle = path.components(separatedBy: "/").first(where: { $0.hasSuffix(".app") }) {
            return String(bundle.dropLast(4))
        }
        return "Another app"
    }
}
