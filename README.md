<p align="center">
  <img src="assets/AppIcon.png" width="128" alt="Oha logo">
</p>

<h1 align="center">Oha</h1>

<p align="center">Select text anywhere on your Mac, tap one key, hear it read aloud.<br>
Runs entirely on your machine. No account, no API key, no cost.</p>

---

Oha is a tiny macOS menu-bar app. Highlight text in any app, tap the **right Command** key, and a natural voice reads it to you. It uses the open [Kokoro](https://huggingface.co/hexgrad/Kokoro-82M) speech model running locally through Core ML.

## Controls

One key does everything: the **right Command** key (⌘ to the right of the space bar).

| Gesture | What happens |
|---|---|
| Tap, with text selected | Starts reading |
| Tap while reading | Pauses |
| Tap while paused | Continues |
| Double-tap | Stops |
| Hold for half a second | Restarts from the beginning |
| Tap with different text selected | Switches to the new text |

Normal shortcuts that use right Command (such as ⌘C) are unaffected: Oha only reacts when the key is pressed and released on its own.

A small pill at the top of the screen shows whether Oha is preparing, reading or paused. The menu-bar icon lets you pick a voice (ten English voices), a speed, and whether Oha opens at login.

## Requirements

- An Apple Silicon Mac
- macOS 15 or later
- A recent Xcode to build (built and tested with Xcode 26.3, Swift 6.2)

## Install

With [Homebrew](https://brew.sh):

```bash
brew install prasanth263/tap/oha
```

```bash
oha
```

Homebrew builds Oha from source, which takes a couple of minutes and needs Xcode.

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

On first launch:

1. macOS asks for **Accessibility** access. Oha needs it to notice the right Command key and to read your selected text. Turn it on in System Settings → Privacy & Security → Accessibility.
2. Oha downloads the Kokoro model from Hugging Face (about 770 MB on disk, stored in `~/.cache/fluidaudio`). This happens once; after that Oha works offline.

> **Note:** Oha is signed locally without a developer certificate, so macOS forgets the Accessibility permission each time you rebuild or upgrade. Remove Oha from the Accessibility list and add it again afterwards.

## How it stays light

- **Core ML engine.** Kokoro runs through [FluidAudio](https://github.com/FluidInference/FluidAudio) inside the app. There is no Python process or local server.
- **Sentence streaming.** The first sentence is spoken while the rest is generated, so a long selection starts as quickly as a short one.
- **Bounded look-ahead.** Oha never generates more than 30 seconds ahead of playback.
- **Nothing running when idle.** The key listener is event-driven and the audio engine is shut off between readings.
- **Always warm, optionally lean.** The model stays loaded so every read starts at once. Turn on "Free Memory When Idle" in the menu to release it after ten idle minutes, at the cost of a slower first read.

Measured on a MacBook Pro with an M4 Pro and 24 GB of memory:

| | |
|---|---|
| Tap to first sound | roughly 0.2–0.3 s |
| Generation speed | about 40× faster than real time |
| CPU when idle | 0% |
| Memory | about 220–310 MB idle with the voice loaded, about 400 MB while reading |

You can run the same engine benchmark yourself:

```bash
swift run -c release OhaBench
```

## Privacy

- Speech is generated on your Mac. Selected text is never sent anywhere.
- The only network use is the one-time model download.
- The key listener only checks *whether* another key was pressed together with right Command. It does not record which keys you press.
- Oha keeps a small diagnostic log at `~/Library/Logs/Oha.log`. It records events such as "tap detected" and character counts, never the text itself.

## Known limits

- Some apps do not expose their selection to other apps. There, Oha briefly presses ⌘C to read the selection and then restores your clipboard. In those apps, double-tap to stop before starting a new selection.
- English voices only for now. Kokoro supports more languages, but they are not wired up.
- The trigger key is fixed to right Command.

## Project layout

| Path | Purpose |
|---|---|
| `Sources/Oha/main.swift` | Menu bar, gestures, permission handling |
| `Sources/Oha/HotKey.swift` | Right Command tap, double-tap and hold detection |
| `Sources/Oha/Selection.swift` | Reading the selected text |
| `Sources/Oha/Reader.swift` | Kokoro synthesis and audio playback |
| `Sources/Oha/TextPrep.swift` | Cleaning text and splitting it into sentences |
| `Sources/Oha/Pill.swift` | The on-screen status pill |
| `Sources/OhaBench` | Command-line speed test |
| `build.sh` | Builds `Oha.app` |

## Credits

- [Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M) by hexgrad, Apache-2.0
- [FluidAudio](https://github.com/FluidInference/FluidAudio) by Fluid Inference, Apache-2.0
- Inspired by [Hex](https://github.com/anomalyco/hex), which does the reverse: voice to text

## Licence

MIT. See [LICENSE](LICENSE).
