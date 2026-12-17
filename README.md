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

- **Fast & low cost (BYOK):** Often faster than Skydive on common tasks, and at parity across most everyday desktop workflows (outside real-time games). Runs best with **Anthropic Claude Haiku 5.5** *(Recommended)* or **OpenAI GPT-6.1 Luna**, with optional local/custom endpoints (**Ollama**, **LM Studio**, **MLX**, **OpenRouter**) under Advanced.
- **Hands-free local voice ($0):** Native offline speech recognition (**Earlybird-29M** + optional **Parakeet Ultra** on the Apple Neural Engine). Say your wake word once to start a session, keep talking naturally, or redirect Benson mid-task.
- **Instant local commands ($0):** Open and close apps or websites (reusing existing browser windows/tabs), live voice scrolling, live dictation, YouTube seeking, window tiling, screen recording, and multi-step undo.
- **Native macOS UI:** Floating status pill (hidden from Benson's own screenshots), adaptive light/dark reply cards, on-screen annotations, interactive step-by-step guides, and an `Option + Space` Notch Command Bar.
- **Private & secure by default:**
  - **Local Privacy Shield** excludes password managers and custom blocked apps from ScreenCaptureKit, Accessibility, and OCR, and masks password fields, API keys, JWTs, PEM keys, SSNs, and credit cards locally before upload.
  - API keys are stored only in macOS Keychain.
  - OS-level **SafetyGate** blocks credential/system tampering, confirms destructive actions, and includes instant kill-switches (`"STOP"`, `Option + Esc`, `Esc × 2`, or moving your mouse).
- **Built-in MCP server (`Benson --mcp`):** Drive macOS safely from Claude Code, Cursor, or Codex.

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

## License

- **Benson:** [MIT License](LICENSE)
- **FluidAudio:** Apache License 2.0 (`Resources/LICENSES/FLUIDAUDIO-LICENSE.txt`)
- **Earlybird-29M / Moonshine:** MIT License (`Resources/LICENSES/EARLYBIRD-LICENSE.txt`)
- **Darian Voice / CMU Dict:** MIT + BSD-2-Clause (`Resources/LICENSES/DARIAN-LICENSE.txt`)
- Optional runtime-downloaded models (**Parakeet Ultra**, **Silero VAD**) are fetched on demand to local Application Support storage and are not bundled in this repository.
