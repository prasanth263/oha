import CryptoKit
import Foundation
import llama

/// Turns a long written reply into a few sentences worth saying aloud, using a
/// small language model that runs on this Mac through llama.cpp.
final class Summarizer: @unchecked Sendable {
    static let fileName = "Qwen3-4B-Instruct-2507-Q4_K_M.gguf"
    static let source = URL(string: "https://huggingface.co/unsloth/Qwen3-4B-Instruct-2507-GGUF/resolve/main/\(fileName)")!
    static let expectedBytes: Int64 = 2_497_281_120
    static let expectedSHA256 = "3605803b982cb64aead44f6c1b2ae36e3acdb41d8e46c8a94c6533bc4c67e597"

    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Oha/models", isDirectory: true)
    static var modelFile: URL { folder.appendingPathComponent(fileName) }

    enum Failure: Error { case download(String), load, tooLong, generation }

    private let queue = DispatchQueue(label: "oha.summarizer", qos: .userInitiated)
    private let lock = NSLock()
    private var model: OpaquePointer?
    private var context: OpaquePointer?
    /// Tokens the context has already processed. A new prompt that starts the same way
    /// (the fixed instructions always do) skips that part.
    private var processed: [llama_token] = []
    private var downloadTask: URLSessionDownloadTask?
    private var preparing: Task<Void, Error>?
    private var unloadWork: DispatchWorkItem?
    private var _state: LoadState = .waiting

    /// waiting: nothing on disk yet. loading: downloading or loading. ready: in memory or on disk.
    var loadState: LoadState {
        lock.lock(); defer { lock.unlock() }
        return _state
    }
    private func set(_ state: LoadState) {
        lock.lock(); _state = state; lock.unlock()
    }

    var isDownloaded: Bool {
        let size = (try? Self.modelFile.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        return size == Self.expectedBytes
    }

    /// Megabytes fetched so far while the model is downloading.
    var downloadedMB: Int {
        lock.lock(); defer { lock.unlock() }
        return Int((downloadTask?.countOfBytesReceived ?? 0) / 1_000_000)
    }

    /// Downloads the model if needed. It is loaded only when there is something to
    /// summarise: loading takes well under a second, so holding gigabytes ready is not worth it.
    func prepare() {
        Task(priority: .utility) {
            guard (try? await self.ready()) != nil else { return }
            // The first start after an install compiles the GPU code, which can take many
            // seconds. Get that over with now rather than during the first summary. Later starts
            // take a moment, so they wait until needed: the engine alone holds about 140 MB.
            let version = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
            guard UserDefaults.standard.string(forKey: "summaryEngineCompiledFor") != version else { return }
            self.queue.async {
                _ = Self.backend
                UserDefaults.standard.set(version, forKey: "summaryEngineCompiledFor")
            }
        }
    }

    /// What is being shortened: an assistant's reply, or text the user selected.
    enum Style { case reply, selection }

    func summarise(_ text: String, style: Style = .reply) async throws -> String {
        try await ready()
        let prompt = Self.prompt(for: text, style: style)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    try self.loadIfNeeded()
                    let started = CFAbsoluteTimeGetCurrent()
                    let result = try self.generate(prompt, maxTokens: style == .reply ? 160 : 260)
                    Log.write(String(format: "summary: %d tokens in (%d cached), %d out, %.1f s",
                                     result.promptTokens, result.cachedTokens, result.newTokens,
                                     CFAbsoluteTimeGetCurrent() - started))
                    self.scheduleUnload()
                    continuation.resume(returning: result.text)
                } catch {
                    self.scheduleUnload()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Frees the model's memory. It reloads from disk on the next summary.
    func unload() {
        queue.async { self.free() }
    }

    /// Frees the model before the process exits. llama.cpp aborts if it is still loaded at that point.
    func shutDown() {
        lock.lock(); stopping = true; lock.unlock()
        queue.sync { self.free() }
    }
    private var stopping = false
    private var isStopping: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopping
    }

    // MARK: Prompt

    /// The part that never changes comes first, so it can stay cached between summaries.
    private struct Prompt { var fixed: String, body: String, ending: String }

    private static func prompt(for text: String, style: Style) -> Prompt {
        let ending = "<|im_end|>\n<|im_start|>assistant\n"
        if style == .selection {
            let system = """
            You turn a piece of text into a short spoken summary for someone who would rather listen than read. \
            Give the main point first, then the few details that matter most, in the order the text presents them. \
            Use three to six plain sentences, at most 120 words. No markdown, lists, code or links. \
            Do not add opinions or anything that is not in the text. Output only the spoken summary.
            """
            return Prompt(fixed: "<|im_start|>system\n\(system)<|im_end|>\n<|im_start|>user\nText:\n\n", body: text, ending: ending)
        }
        let system = """
        You turn a coding assistant's written reply into a short spoken update for the person it is working with. \
        Say only what they need to hear, in this order: the outcome; then anything that failed, could not be run or \
        tested, or is left undone or uncommitted (never skip these); then the decision or action needed from them. \
        Leave out how the work was done. Use two to four plain sentences, at most 70 words. \
        Keep the assistant's first-person voice. No markdown, lists, code, file paths or commands. \
        Do not add anything that is not in the reply. Output only the spoken update.
        """
        return Prompt(fixed: "<|im_start|>system\n\(system)<|im_end|>\n<|im_start|>user\nReply:\n\n", body: text, ending: ending)
    }

    // MARK: Download

    private func ready() async throws {
        if let preparing { return try await preparing.value }
        if isDownloaded {
            if loadState != .ready { set(.ready) }
            return
        }
        let task = Task { try await self.download() }
        preparing = task
        defer { preparing = nil }
        try await task.value
    }

    private func download() async throws {
        set(.loading)
        Log.write("summary model: downloading")
        do {
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            let temp: URL = try await withCheckedThrowingContinuation { continuation in
                let task = URLSession.shared.downloadTask(with: Self.source) { url, response, error in
                    if let error { return continuation.resume(throwing: error) }
                    guard let url, (response as? HTTPURLResponse)?.statusCode == 200 else {
                        return continuation.resume(throwing: Failure.download("unexpected response"))
                    }
                    // The system deletes the file when this handler returns, so move it now.
                    let kept = Self.folder.appendingPathComponent(Self.fileName + ".part")
                    try? FileManager.default.removeItem(at: kept)
                    do {
                        try FileManager.default.moveItem(at: url, to: kept)
                        continuation.resume(returning: kept)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                self.lock.lock(); self.downloadTask = task; self.lock.unlock()
                task.resume()
            }
            clearDownloadTask()
            guard try Self.sha256(of: temp) == Self.expectedSHA256 else {
                try? FileManager.default.removeItem(at: temp)
                throw Failure.download("checksum mismatch")
            }
            try? FileManager.default.removeItem(at: Self.modelFile)
            try FileManager.default.moveItem(at: temp, to: Self.modelFile)
            set(.ready)
            Log.write("summary model: downloaded")
        } catch {
            clearDownloadTask()
            set(.failed)
            Log.write("summary model: download failed: \(error)")
            throw error
        }
    }

    private func clearDownloadTask() {
        lock.lock(); downloadTask = nil; lock.unlock()
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Model (always on `queue`)

    private static let backend: Void = {
        let started = CFAbsoluteTimeGetCurrent()
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
        Log.write(String(format: "summary engine: ready in %.1f s", CFAbsoluteTimeGetCurrent() - started))
    }()

    private func loadIfNeeded() throws {
        unloadWork?.cancel()
        guard !isStopping else { throw Failure.load }
        guard context == nil else { return }
        _ = Self.backend
        let started = CFAbsoluteTimeGetCurrent()
        var modelParams = llama_model_default_params()
        modelParams.n_gpu_layers = 999
        guard let model = llama_model_load_from_file(Self.modelFile.path, modelParams) else { throw Failure.load }
        var contextParams = llama_context_default_params()
        // Working memory is reserved up front for the whole context, so keep it to what a
        // summary needs and store it in 8 bits: about 0.5 GB in all instead of 1.35 GB.
        contextParams.n_ctx = 4096
        contextParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        contextParams.type_k = GGML_TYPE_Q8_0
        contextParams.type_v = GGML_TYPE_Q8_0
        contextParams.n_batch = 512
        contextParams.n_threads = 4
        contextParams.n_threads_batch = 4
        guard let context = llama_init_from_model(model, contextParams) else {
            llama_model_free(model)
            throw Failure.load
        }
        self.model = model
        self.context = context
        Log.write(String(format: "summary model: loaded in %.1f s", CFAbsoluteTimeGetCurrent() - started))
    }

    private func free() {
        if let context { llama_free(context) }
        if let model { llama_model_free(model) }
        if context != nil { Log.write("summary model: unloaded") }
        context = nil
        model = nil
        processed = []
    }

    /// Releases the memory once summaries have not been needed for a while.
    private func scheduleUnload() {
        unloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.free() }
        unloadWork = work
        queue.asyncAfter(deadline: .now() + 120, execute: work)
    }

    private struct Output { var text: String, promptTokens: Int, cachedTokens: Int, newTokens: Int }

    private func tokens(_ text: String, vocab: OpaquePointer?, special: Bool) throws -> [llama_token] {
        var buffer = [llama_token](repeating: 0, count: text.utf8.count + 16)
        let count = llama_tokenize(vocab, text, Int32(text.utf8.count), &buffer, Int32(buffer.count), special, special)
        guard count >= 0 else { throw Failure.generation }
        return Array(buffer[0..<Int(count)])
    }

    private func generate(_ prompt: Prompt, maxTokens: Int) throws -> Output {
        guard let model, let context else { throw Failure.load }
        let vocab = llama_model_get_vocab(model)

        let fixed = try tokens(prompt.fixed, vocab: vocab, special: true)
        let ending = try tokens(prompt.ending, vocab: vocab, special: true)
        // The text itself is never allowed to carry control tokens.
        var body = try tokens(prompt.body, vocab: vocab, special: false)
        let gap = try tokens("\n[…]\n", vocab: vocab, special: false)
        let room = Int(llama_n_ctx(context)) - fixed.count - ending.count - gap.count - maxTokens - 8
        guard room > 0 else { throw Failure.tooLong }
        if body.count > room {
            // Keep the opening and the ending, where the outcome and the asks are.
            let head = room * 2 / 3
            body = Array(body.prefix(head)) + gap + Array(body.suffix(room - head))
        }
        var tokens = fixed + body + ending

        // Reuse whatever the previous prompt had in common with this one, at least leaving the last token to process.
        let memory = llama_get_memory(context)
        var cached = zip(processed, tokens).prefix { $0 == $1 }.count
        cached = min(cached, tokens.count - 1)
        processed = []
        if cached == 0 || !llama_memory_seq_rm(memory, 0, Int32(cached), -1) {
            llama_memory_clear(memory, true)
            cached = 0
        }

        var offset = cached
        while offset < tokens.count {
            guard !isStopping else { throw Failure.generation }
            let size = min(512, tokens.count - offset)
            let status = tokens.withUnsafeMutableBufferPointer { buffer in
                llama_decode(context, llama_batch_get_one(buffer.baseAddress! + offset, Int32(size)))
            }
            guard status == 0 else { throw Failure.generation }
            offset += size
        }
        processed = tokens

        guard let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params()) else { throw Failure.generation }
        defer { llama_sampler_free(sampler) }
        llama_sampler_chain_add(sampler, llama_sampler_init_top_k(40))
        llama_sampler_chain_add(sampler, llama_sampler_init_top_p(0.9, 1))
        llama_sampler_chain_add(sampler, llama_sampler_init_temp(0.3))
        llama_sampler_chain_add(sampler, llama_sampler_init_dist(UInt32.random(in: 1...UInt32.max)))

        var bytes = [UInt8]()
        var produced = 0
        var piece = [CChar](repeating: 0, count: 256)
        while produced < maxTokens, !isStopping {
            var token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, token) { break }
            let length = llama_token_to_piece(vocab, token, &piece, Int32(piece.count), 0, false)
            if length > 0 { bytes.append(contentsOf: piece[0..<Int(length)].map { UInt8(bitPattern: $0) }) }
            produced += 1
            guard llama_decode(context, llama_batch_get_one(&token, 1)) == 0 else { break }
        }
        let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.generation }
        return Output(text: text, promptTokens: tokens.count, cachedTokens: cached, newTokens: produced)
    }
}
