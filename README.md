<p align="center">
  <img src="docs/icon.png" width="96" height="96" alt="Benson app icon" />
</p>

<h1 align="center">Benson</h1>

<p align="center">
  A native macOS (Apple Silicon, macOS 14+) voice and vision desktop agent built in Swift 6.<br/>
  Watches your screen when needed, listens 100% locally ($0 voice API fees), and controls your Mac with your own API keys (BYOK).
</p>

<p align="center">
  <img src="docs/hud-states.png" width="560" alt="Benson Listening, Thinking, and Working status pills" />
</p>

https://github.com/user-attachments/assets/a097c641-787c-4eeb-92fe-eb5b4cdb278a

## Features

- **Fast & low cost (BYOK):** Often faster than Skydive on common tasks, and at parity across most everyday desktop workflows (outside real-time games). Runs best with **Anthropic Claude Haiku 5.5** *(Recommended)* or **OpenAI GPT-6 Luna**, with optional local/custom endpoints (**Ollama**, **LM Studio**, **MLX**, **OpenRouter**, plus a 1-click **Vercel DeepSeek 1k/s** preset) under Advanced. Uses adaptive screenshot resolution (`1024px` routine, `1280px` detail/annotations) and deterministic prompt caching.
- **Hands-free local voice ($0):** Native offline speech recognition with a selectable **Voice Engine** picker: **Earlybird-29M** (fast streaming trigger) + optional **Parakeet Ultra** on the Apple Neural Engine (recommended, ~2.5x better on casual speech, with automatic custom vocabulary boosting), built-in **Apple Speech**, or optional cloud refine (**OpenAI** `gpt-4o-mini-transcribe` or **Groq** `whisper-large-v3-turbo`). Includes **Silero VAD** speech detection and opt-in **Smart Turn v3.2** (Beta, ~16 MB CoreML download) to detect when you finish a thought. Say your wake word once to start a session, keep talking naturally, or redirect Benson mid-task.
- **Optional offline voice replies:** Build the standalone [Darian Voice](https://github.com/AustinAWay/Darian-Voice) binaries (not bundled in git) and place them in `Resources/Darian/` before running `./scripts/build_app.sh`.
- **Instant local commands ($0):** Open and close apps or websites (reusing exact-host browser tabs), live voice scrolling, live dictation, YouTube seeking, window tiling, screen recording, and multi-step undo.
- **Native macOS UI:** Floating status pill (hidden from Benson's own screenshots), live-streaming adaptive light/dark reply cards (hover to pause, scroll long replies, or copy), OCR-snapped on-screen annotations, interactive step-by-step guides, an `Option + Space` Notch Command Bar, optional **Launch at Login**, and a keyless **Try Demo** preview.
- **Private & secure by default:**
  - **Local Privacy Shield** excludes password managers and custom blocked apps from ScreenCaptureKit, Accessibility, and OCR, and masks password fields, API keys, JWTs, PEM keys, SSNs, and credit cards locally before upload.
  - API keys are stored only in macOS Keychain.
  - OS-level **SafetyGate** blocks credential/system tampering, confirms destructive actions, and includes instant kill-switches (`"STOP"`, `Option + Esc`, `Esc × 2`, or moving your mouse).
- **Built-in MCP server (`Benson --mcp`):** Drive macOS safely from Claude Code, Cursor, or Codex with `benson_*` tools (legacy `jarvis_*` aliases still accepted).

## Build & Run

Requires Apple Silicon Mac running macOS 14+ and Xcode / Swift 6.2.

```zsh
git clone https://github.com/kenveroworks/benson.git
cd benson
swift test
./scripts/build_app.sh
open build/Benson.app
```

1. Click **Benson** in the menu bar.
2. Add an **Anthropic** *(Recommended)* or **OpenAI** API key.
3. Grant **Microphone**, **Accessibility**, and **Screen Recording** permissions.
4. Say **"Benson, open YouTube"** or press **`Option + Space`** to type.

> Tip: Create a self-signed code-signing certificate named `Benson Local Dev` in Keychain Access so `./scripts/build_app.sh` preserves macOS Accessibility, Screen Recording, and Keychain permissions across rebuilds. Without it, ad-hoc signing asks you to re-grant permissions after updates.

## License

- **Benson:** [MIT License](LICENSE)
- **FluidAudio:** Apache License 2.0 (`Resources/LICENSES/FLUIDAUDIO-LICENSE.txt`)
- **Earlybird-29M / Moonshine:** MIT License (`Resources/LICENSES/EARLYBIRD-LICENSE.txt`)
- **Darian Voice / CMU Dict:** MIT + BSD-2-Clause (`Resources/LICENSES/DARIAN-LICENSE.txt`)
- Optional runtime-downloaded models (**Parakeet Ultra** CC-BY-4.0, **Silero VAD**, **Smart Turn v3.2** BSD-2-Clause) are fetched on demand to local Application Support storage and are not bundled in this repository.
