import AVFoundation
import FluidAudio

/// Owns the Kokoro model and audio playback. Text is synthesized piece by piece,
/// a little ahead of playback, so long selections start fast and stay light.
@MainActor
final class Reader {
    enum Phase { case idle, speaking, paused }

    private(set) var phase: Phase = .idle
    /// True between a request and its first audible sound (model load or first sentence).
    private(set) var preparing = false
    /// The text being read, or the last text read.
    private(set) var currentText: String?
    var onChange: (() -> Void)?
    var onError: ((String) -> Void)?
    /// Whether the voice model has been downloaded and loaded at least once.
    private(set) var loadState: LoadState = .waiting

    var voice: String {
        get { UserDefaults.standard.string(forKey: "voice") ?? "af_heart" }
        set { UserDefaults.standard.set(newValue, forKey: "voice") }
    }
    var speed: Float {
        get { let v = UserDefaults.standard.float(forKey: "speed"); return v == 0 ? 1.0 : v }
        set { UserDefaults.standard.set(newValue, forKey: "speed") }
    }

    private let lookAheadSeconds = 30.0          // never synthesize further ahead than this
    private let unloadAfterIdle: TimeInterval = 600   // only when "Free Memory When Idle" is on
    /// Off by default: keeping the model loaded is what makes every read start instantly.
    var freeMemoryWhenIdle: Bool {
        get { UserDefaults.standard.bool(forKey: "freeMemoryWhenIdle") }
        set {
            UserDefaults.standard.set(newValue, forKey: "freeMemoryWhenIdle")
            if phase == .idle { scheduleUnload() }
        }
    }

    private var manager: KokoroAneManager?
    private var modelLoaded = false
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var session = 0
    private var task: Task<Void, Never>?
    private var pendingBuffers = 0
    private var queuedSeconds = 0.0
    private var generationDone = false
    private var unloadTimer: Timer?
    private var requestedAt = 0.0
    private var loadedAt = 0.0
    private static let debug = ProcessInfo.processInfo.environment["OHA_DEBUG"] != nil

    init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.outputDeviceChanged() }
        }
    }

    /// Loads the model in the background so the first read starts quickly.
    func warmUp() {
        Task(priority: .utility) { [weak self] in
            _ = try? await self?.loadedManager()
            self?.scheduleUnload()
        }
    }

    // MARK: Controls

    func speak(_ text: String) {
        halt()
        let cleaned = TextPrep.clean(text)
        let pieces = TextPrep.pieces(cleaned)
        guard !pieces.isEmpty else { return }
        currentText = text
        session += 1
        let id = session
        pendingBuffers = 0
        queuedSeconds = 0
        generationDone = false
        phase = .speaking
        preparing = true
        unloadTimer?.invalidate()
        onChange?()

        let voice = self.voice
        let speed = self.speed
        requestedAt = CACurrentMediaTime()
        _ = startEngine()   // spin the audio device up while the first words are synthesized
        // High priority so the first words are not queued behind background work. The total
        // work is small (about 40x faster than real time) and capped by the look-ahead limit.
        task = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let manager = try await self.loadedManager()
                self.loadedAt = CACurrentMediaTime()
                for piece in pieces {
                    while self.session == id, self.queuedSeconds > self.lookAheadSeconds {
                        try await Task.sleep(for: .milliseconds(200))
                    }
                    try Task.checkCancellation()
                    let result = try await manager.synthesizeDetailed(text: piece, voice: voice, speed: speed)
                    try Task.checkCancellation()
                    self.enqueue(result.samples, session: id)
                }
                self.generationFinished(session: id)
            } catch is CancellationError {
            } catch {
                guard self.session == id else { return }
                self.halt()
                self.onChange?()
                self.onError?("Couldn't read that")
                Log.write("synthesis failed: \(error)")
            }
        }
    }

    func pause() {
        guard phase == .speaking else { return }
        node.pause()
        engine.pause()
        phase = .paused
        onChange?()
    }

    func resume() {
        guard phase == .paused else { return }
        phase = .speaking
        if pendingBuffers > 0, startEngine() { node.play() }
        onChange?()
    }

    func stop() {
        halt()
        scheduleUnload()
        onChange?()
    }

    func restart() {
        if let currentText { speak(currentText) }
    }

    // MARK: Internals

    private func halt() {
        session += 1
        task?.cancel()
        task = nil
        node.stop()
        engine.stop()
        phase = .idle
        preparing = false
    }

    private func loadedManager() async throws -> KokoroAneManager {
        let manager = self.manager ?? KokoroAneManager(version: .v3)
        self.manager = manager
        if !modelLoaded {
            if loadState != .ready { loadState = .loading }
            do {
                try await manager.initialize(preloadVoices: [voice], prewarm: .stages)
            } catch {
                loadState = .failed
                Log.write("voice model failed to load: \(error)")
                throw error
            }
            // One discarded run so the text front end and every stage are hot before the first real read.
            try? await manager.prepareEnglishFrontend()
            _ = try? await manager.synthesizeDetailed(text: "Ready when you are, right now.", voice: voice, speed: speed)
            modelLoaded = true
            loadState = .ready
        }
        return manager
    }

    private func enqueue(_ samples: [Float], session id: Int) {
        guard id == session, phase != .idle, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData![0].update(from: source.baseAddress!, count: samples.count)
        }
        let seconds = Double(samples.count) / format.sampleRate
        pendingBuffers += 1
        queuedSeconds += seconds
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.bufferPlayed(session: id, seconds: seconds) }
        }
        if phase == .speaking, startEngine() { node.play() }
        if preparing {
            Log.write(String(format: "first sound after %.0f ms (model ready after %.0f ms)",
                             (CACurrentMediaTime() - requestedAt) * 1000, (loadedAt - requestedAt) * 1000))
            if Self.debug {
                NSLog("Oha: first sound after %.0f ms", (CACurrentMediaTime() - requestedAt) * 1000)
            }
            preparing = false
            onChange?()
        }
    }

    private func bufferPlayed(session id: Int, seconds: Double) {
        guard id == session else { return }
        pendingBuffers -= 1
        queuedSeconds -= seconds
        finishIfDone()
    }

    private func generationFinished(session id: Int) {
        guard id == session else { return }
        generationDone = true
        finishIfDone()
    }

    private func finishIfDone() {
        guard generationDone, pendingBuffers <= 0, phase != .idle else { return }
        if Self.debug { NSLog("Oha: finished after %.1f s", CACurrentMediaTime() - requestedAt) }
        stop()
    }

    private func startEngine() -> Bool {
        if engine.isRunning { return true }
        do {
            try engine.start()
            return true
        } catch {
            Log.write("audio engine failed to start: \(error)")
            return false
        }
    }

    private func outputDeviceChanged() {
        // Headphones plugged or unplugged: keep going on the new device.
        guard phase == .speaking, pendingBuffers > 0 else { return }
        if startEngine() { node.play() }
    }

    /// Frees the voice model if nothing is being read. The next read loads it again, about a second slower.
    func unloadIfIdle() {
        guard phase == .idle, modelLoaded else { return }
        modelLoaded = false
        Log.write("voice model: unloaded, the Mac is short of memory")
        Task { [manager] in await manager?.cleanup() }
    }

    private func scheduleUnload() {
        unloadTimer?.invalidate()
        guard freeMemoryWhenIdle else { return }
        unloadTimer = Timer.scheduledTimer(withTimeInterval: unloadAfterIdle, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase == .idle, self.modelLoaded else { return }
                self.modelLoaded = false
                await self.manager?.cleanup()
            }
        }
    }
}
