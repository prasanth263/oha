import FluidAudio
import Foundation

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
/// Memory charged to this process, the figure Activity Monitor shows.
func memoryMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return Double(info.phys_footprint) / 1_048_576
}

let voice = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "af_heart"
let out = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : nil

print(String(format: "empty process: memory %.0f MB", memoryMB()))
let t0 = now()
let m = KokoroAneManager(version: .v3)
try await m.initialize(preloadVoices: [voice], prewarm: .stages)
print(String(format: "load+prewarm: %.2fs  memory %.0f MB", now() - t0, memoryMB()))

let short = "The quick brown fox jumps over the lazy dog."
let medium = "Hex converts my voice to text, which is incredible. Now I also want the reverse. When I select some text and tap a key, I should hear it read aloud, clearly and without delay."
let long = String(repeating: medium + " ", count: 6)

for (name, text) in [("short", short), ("short2", short), ("medium", medium), ("long", long)] {
    let t = now()
    var first: Double? = nil
    var audio = 0.0
    var n = 0
    for try await c in m.synthesizeStreaming(text: text, voice: voice) {
        if first == nil { first = now() - t }
        audio += c.durationSeconds
        n += 1
    }
    let total = now() - t
    print(String(format: "%@: %d chars, first audio %.0f ms, total %.2fs for %.1fs audio (%.0fx realtime), %d chunks, memory %.0f MB",
                 name, text.count, (first ?? 0) * 1000, total, audio, audio / total, n, memoryMB()))
}
if let out {
    let wav = try await m.synthesize(text: medium, voice: voice)
    try wav.write(to: URL(fileURLWithPath: out))
    print("wrote", out)
}

// Speech-to-text check: transcribe the clip we just synthesized (or any file passed as arg 3).
if let path = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : out {
    let t1 = now()
    let models = try await AsrModels.downloadAndLoad(version: .v2)
    let asr = AsrManager(config: .default)
    try await asr.loadModels(models)
    print(String(format: "asr load: %.2fs  memory %.0f MB", now() - t1, memoryMB()))
    let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(URL(fileURLWithPath: path))
    for _ in 0..<2 {
        var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        let t2 = now()
        let result = try await asr.transcribe(samples, decoderState: &state)
        print(String(format: "asr: %.1fs audio in %.0f ms, memory %.0f MB", Double(samples.count) / 16_000, (now() - t2) * 1000, memoryMB()))
        print("text:", result.text)
    }
}

// What freeing each model gives back, and what it costs to bring it back.
await m.cleanup()
try await Task.sleep(for: .seconds(1))
print(String(format: "voice freed: memory %.0f MB", memoryMB()))
let t3 = now()
try await m.initialize(preloadVoices: [voice], prewarm: .stages)
print(String(format: "voice reload: %.2fs  memory %.0f MB", now() - t3, memoryMB()))
