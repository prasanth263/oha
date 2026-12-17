<p align="center">
  <img src="assets/AppIcon.png" width="128" alt="Oha logo">
</p>

<h1 align="center">Oha</h1>

<p align="center">Tap a key to hear selected text read aloud. Hold a key to type with your voice.<br>
Runs entirely on your Mac. No account, no API key, no cost.</p>

---

Oha is a tiny macOS menu-bar app that works offline:

- **Read aloud.** Highlight text in any app, tap **right Command**, and a natural voice reads it. Uses the open [Kokoro](https://huggingface.co/hexgrad/Kokoro-82M) speech model.
- **Dictation.** Hold **Option**, speak, release, and your words are typed at the cursor. Uses NVIDIA's open [Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2) model (English).
- **Spoken summaries (optional).** Hear the short version of a long selection, or of each reply Claude Code finishes. Uses the open [Qwen3 4B](https://huggingface.co/Qwen/Qwen3-4B-Instruct-2507) model.

Speech runs through Core ML and summaries through llama.cpp, all on your Mac.

## Controls

### Read aloud: right Command

| Gesture | What happens |
|---|---|
| Tap, with text selected | Starts reading |
| Tap while reading | Pauses |
| Tap while paused | Continues |
| Double-tap | Stops |
| Hold for half a second | Restarts from the beginning |
| Tap with different text selected | Switches to the new text |

### Dictation: Option

| Gesture | What happens |
|---|---|
| Hold, speak, release | Types what you said at the cursor |
| Double-tap | Keeps listening; tap once more to finish |
| Esc while listening | Cancels |

Starting to dictate stops anything Oha is reading.

Normal shortcuts that use these keys (⌘C, ⌥←) are unaffected: Oha only reacts when the key is pressed on its own, and the microphone stays off for ordinary shortcuts.

A small pill at the top of the screen shows what Oha is doing. The menu-bar icon lets you pick a voice (ten English voices) and a speed, turn dictation off, and open Oha at login.

### Summaries

Both are off by default and share one model, a 2.5 GB download the first time you turn either on.

- **Summarise Long Selections** (menu). Selections over 600 characters are summarised before being read. Shorter ones are read word for word. Above about 14,000 characters only the beginning and end are summarised.
- **Read Claude Code Replies Aloud** (menu or setup window). When [Claude Code](https://claude.com/claude-code) finishes a reply, Oha says what was done, what failed, and what it needs from you. Only the session you last sent a message to speaks. If any app is using the microphone, Oha waits until it is free.

Turning on the Claude Code option adds one `Stop` hook to `~/.claude/settings.json`, after saving a copy as `settings.json.before-oha`. Turning it off removes the hook.

Summaries come from a small model and can miss or misstate things. Check the original before acting on one.

Other programs can send text too, while the option is on:

```bash
echo "Build finished" | Oha.app/Contents/MacOS/Oha --announce my-script
```

### Changing the keys

Open **Setup and Shortcuts…** from the menu, press **Change**, then press the key you want. Either Command, Option or Control key, or fn, can be used.

### If another app uses the same key

macOS does not arbitrate lone modifier keys: every app watching a key reacts to it. To keep your words from being typed twice, Oha checks which programs switch the microphone on during your key press. If another app starts recording at that moment, Oha stays silent for that press and tells you which app it was. The fix is to give one of the two a different key.

This cannot catch an app that keeps the microphone open all the time, or one that is slow to start recording. The setup window's "Try it" box double-checks by confirming your words landed once.

## Requirements

- An Apple Silicon Mac
- macOS 15 or later
- Apple's Command Line Tools 16 or later to build, or Xcode 16 or later (tested with Command Line Tools 16.2 and Xcode 26.3)

## Install

With [Homebrew](https://brew.sh):

```bash
brew install prasanth263/tap/oha
```

```bash
oha
```

Homebrew builds Oha from source, which takes a couple of minutes. It needs Apple's Command Line Tools, not the full Xcode.

Or build it yourself:

```bash
git clone https://github.com/prasanth263/oha.git
```

```bash
cd oha && ./build.sh
```

```bash
open Oha.app
```

On first launch a setup window walks through five steps:

1. **Permissions.** Accessibility, so Oha can notice your shortcut keys, read selected text and paste dictated text. Microphone, used only while you hold the dictation key.
2. **Models.** Downloaded once from Hugging Face: about 770 MB for the reading voice and 450 MB for speech recognition. After that Oha works offline.
3. **Shortcuts.** Keep the defaults or choose your own keys.
4. **Claude Code.** Optionally have its replies read aloud.
5. **Try it.** A sentence to read aloud and a box to dictate into.

> **Note:** Oha is signed locally without a developer certificate, so macOS forgets the Accessibility permission each time you rebuild or upgrade. Remove Oha from the Accessibility list and add it again afterwards.

### If the build fails

Errors that mention `swiftLanguageMode`, `'v15'` or `redefinition of module 'SwiftBridging'` come from files that older versions of the Command Line Tools left behind. Remove the tools and install them again:

```bash
sudo rm -rf /Library/Developer/CommandLineTools
```

```bash
xcode-select --install
```

## How it stays light

- **Core ML engine.** Kokoro runs through [FluidAudio](https://github.com/FluidInference/FluidAudio) inside the app. There is no Python process or local server.
- **Sentence streaming.** The first sentence is spoken while the rest is generated, so a long selection starts as quickly as a short one.
- **Bounded look-ahead.** Oha never generates more than 30 seconds ahead of playback.
- **Nothing running when idle.** The key listener is event-driven and the audio engine is shut off between readings.
- **Summaries on demand.** The summary model loads in under a second when there is something to summarise and is freed after two idle minutes, or sooner if macOS reports the Mac is short of memory. Its 2.5 GB file is mapped, so macOS can drop those pages whenever it needs the room.
- **Always warm, optionally lean.** The voice model stays loaded so every read starts at once. Turn on "Free Memory When Idle" in the menu to release it after ten idle minutes, at the cost of a slower first read.

Measured on a MacBook Pro with an M4 Pro and 24 GB of memory:

| | |
|---|---|
| Tap to first sound | roughly 0.2–0.3 s |
| Generation speed | about 40× faster than real time |
| CPU when idle | 0% |
| Dictation, release to typed text | about 0.5 s for a few seconds of speech |
| Summary of a 1,000–2,300 character text | about 1.5–3 s |
| Memory (as Activity Monitor counts it) | about 300–425 MB idle, about 900 MB while a summary is being written and for two minutes after |

You can run the same engine benchmark yourself:

```bash
swift run -c release OhaBench
```

## Privacy

- Speech is generated and recognised on your Mac. Neither selected text nor recorded audio is sent anywhere, and audio is not saved.
- Summaries are written on your Mac. Text handed over by other programs passes through a private folder and is deleted as soon as it is read.
- To tell which Claude Code session is current, Oha reads the timestamps of your messages in `~/.claude/projects`.
- The only network use is the one-time download of each model.
- The microphone is opened only while the dictation key is held.
- The key listener only checks *whether* another key was pressed together with a shortcut key. It does not record which keys you press.
- To warn about key clashes, Oha looks at the names of running apps and at which apps have the microphone open. This stays on your Mac.
- Oha keeps a small diagnostic log at `~/Library/Logs/Oha.log`. It records events such as "tap detected" and character counts, never the text itself.

## Known limits

- Some apps do not expose their selection to other apps. There, Oha briefly presses ⌘C to read the selection and then restores your clipboard. In those apps, double-tap to stop before starting a new selection.
- English voices only for now. Kokoro supports more languages, but they are not wired up.
- Dictation is English only and pastes plain text; there is no history or custom vocabulary.
- Dictated text is inserted by pasting, so your clipboard is replaced for a moment and then restored.

## Project layout

| Path | Purpose |
|---|---|
| `Sources/Oha/main.swift` | Menu bar and wiring |
| `Sources/Oha/HotKey.swift` | Tap, double-tap and hold detection for both keys |
| `Sources/Oha/Dictation.swift` | Microphone capture, Parakeet transcription, pasting, clash detection |
| `Sources/Oha/Summarizer.swift` | Summary model download and generation |
| `Sources/Oha/Announce.swift` | Text from other programs and the Claude Code hook |
| `Sources/Oha/Setup.swift` | First-run setup window |
| `Sources/Oha/Settings.swift` | Shortcut choices and known-app warnings |
| `Sources/Oha/Selection.swift` | Reading the selected text |
| `Sources/Oha/Reader.swift` | Kokoro synthesis and audio playback |
| `Sources/Oha/TextPrep.swift` | Cleaning text and splitting it into sentences |
| `Sources/Oha/Pill.swift` | The on-screen status pill |
| `Sources/OhaBench` | Command-line speed test |
| `build.sh` | Builds `Oha.app` |

## Credits

- [Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M) by hexgrad, Apache-2.0
- [Parakeet TDT 0.6B v2](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2) by NVIDIA, CC-BY-4.0
- [Qwen3-4B-Instruct-2507](https://huggingface.co/Qwen/Qwen3-4B-Instruct-2507) by Alibaba's Qwen team, Apache-2.0
- [llama.cpp](https://github.com/ggml-org/llama.cpp), MIT
- [FluidAudio](https://github.com/FluidInference/FluidAudio) by Fluid Inference, Apache-2.0
- Inspired by [Hex](https://github.com/anomalyco/hex), whose press-and-hold dictation set the bar

## Licence

MIT. See [LICENSE](LICENSE).
