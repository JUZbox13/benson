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


## ChatGPT, Gemini and OpenRouter (this fork)

- **ChatGPT (sign in):** choose *ChatGPT (sign in)* in the Benson menu and click **Continue with ChatGPT**. Benson uses OpenAI's official *Sign in with ChatGPT* flow for open-source apps, so eligible requests count toward your ChatGPT plan instead of an API key. Manage or cap Benson's usage in ChatGPT → Settings → Usage.
- **Gemini (API key):** paste a free key from [Google AI Studio](https://aistudio.google.com/apikey). Gemini CLI / Antigravity sign-ins are not used, because Google's terms forbid third-party apps from reusing them.
- **OpenRouter (API key):** paste an OpenRouter key and pick any vision + tool-calling model.
- Claude subscription sign-in is not offered: Anthropic's terms only allow Claude Free/Pro/Max OAuth in Claude's own apps. Use an Anthropic API key or OpenRouter for Claude models.

## Features

- **Fast & low cost (BYOK):** Tuned for **Anthropic Claude Haiku 5.5** *(strongly recommended for accurate clicking; also works via OpenRouter as `anthropic/claude-haiku-5-5`)*. Also supports **OpenAI GPT-6 Luna** (stateless `store: false`), plus **experimental** custom/local endpoints (**Ollama**, **LM Studio**, **MLX**, **OpenRouter**, plus a 1-click **Vercel DeepSeek 1k/s** preset) under Advanced. Non-Haiku models (especially Gemini via custom OpenAI-compatible endpoints) currently miss clicks more often; Gemini Decision 2 is an optional helper only, not a supported main brain yet. Includes opt-in **Deep Model Escalation** (Sonnet 5.5 / Sol on hard or stuck turns), **OpenAI Fast Mode** (`service_tier: fast`, ~2x token cost), **OpenAI WebSocket Mode (Beta)** (persistent connection with automatic REST fallback), **Speculative Open-Mic Overlap**, a faster static-screen and Turn-1 pipeline, adaptive screenshot resolution (`1024px` routine, `1280px` detail/annotations), and deterministic prompt caching.
- **Hands-free local voice ($0):** Native offline speech recognition with a selectable **Voice Engine** picker: **Earlybird-29M** (fast streaming trigger) + optional **Parakeet Ultra** on the Apple Neural Engine (recommended, ~2.5x better on casual speech, with automatic custom vocabulary boosting), built-in **Apple Speech**, or optional cloud refine (**OpenAI** `gpt-4o-mini-transcribe` or **Groq** `whisper-large-v3-turbo`). Includes **Silero VAD** speech detection, opt-in **Smart Turn v3.2** (Beta, ~16 MB CoreML download) to detect when you finish a thought, opt-in **Voice ID** (`wespeaker_v2`, Beta, macOS 15+, ~8 MB, stores only a ~1 KB local fingerprint and zero raw audio), and opt-in **Speaker Echo Cancellation** (`LocalVQE`, Beta, macOS 14.2+, ~19 MB, cancels loud laptop-speaker media via Core Audio Process Tap). Say your wake word once to start a session, keep talking naturally, or redirect Benson mid-task.
- **Optional offline voice replies:** Build the standalone [Darian Voice](https://github.com/AustinAWay/Darian-Voice) binaries (not bundled in git) and place them in `Resources/Darian/` before running `./scripts/build_app.sh`.
- **Instant local commands & routines ($0):** Open and close apps or websites (reusing exact-host browser tabs), custom **`shortcuts.md`** voice routines, live voice scrolling, live dictation, YouTube seeking, window tiling, screen recording, and multi-step undo.
- **Native macOS UI & grounding:** Fixed 1-word, transcription-free floating status pill (hidden from Benson's own screenshots) with a voice-reactive orb and spring animations, warm glass chimes, a silent `Option + Space` Notch Command Bar, active watcher indicator, draining countdown bars on Undo and Confirm, live-streaming adaptive light/dark reply cards (safe inline Markdown, 1-click actions, recall/copy last reply from the menu bar, hover to pause, scroll long replies), stronger grounding (AX BFS + 2x Retina zoom), OCR-snapped semantic on-screen drawings, interactive step-by-step guides, optional **Launch at Login**, and a keyless **Try Demo** preview.
- **Private & secure by default:**
  - Hardened **Local Privacy Shield** excludes password managers and custom blocked apps from ScreenCaptureKit, Accessibility, and OCR, and masks password fields, API keys, JWTs, PEM keys, SSNs, and credit cards locally before upload.
  - API keys are stored only in macOS Keychain.
  - Hardened OS-level **SafetyGate** blocks credential/system tampering, confirms destructive actions, and includes instant kill-switches (`"STOP"`, `Option + Esc`, `Esc × 2`, or moving your mouse).
- **Hardened MCP server (`Benson --mcp`):** Drive macOS safely from Claude Code, Cursor, or Codex with `benson_*` tools (legacy `jarvis_*` aliases still accepted), covered by macOS PR CI.

## Build & Run

Requires Apple Silicon Mac running macOS 14+ and Xcode / Swift 6.2. Prebuilt Apple Silicon release zips (unsigned/ad-hoc signed, with `SHA256SUMS.txt`) are also attached on [GitHub Releases](https://github.com/kenveroworks/benson/releases).

> **Opening the prebuilt zip:** Because CI builds aren't Apple-notarized yet, macOS may say it can't verify `Benson.app`. Move it to `/Applications` and either click **Open Anyway** in **System Settings -> Privacy & Security**, or run:
> ```zsh
> xattr -dr com.apple.quarantine /Applications/Benson.app
> ```
> Building from source below avoids this prompt completely.

```zsh
git clone https://github.com/kenveroworks/benson.git
cd benson
swift test
./scripts/build_app.sh
open build/Benson.app
```

1. Click **Benson** in the menu bar.
2. Add an **Anthropic** API key *(recommended, runs Claude Haiku 5.5; OpenAI and OpenRouter are also supported, and local/custom models are experimental)*.
3. Grant **Microphone**, **Accessibility**, and **Screen Recording** permissions.
4. Say **"Benson, open YouTube"** or press **`Option + Space`** to type.

For **OpenRouter**, save your [API key](https://openrouter.ai/settings/keys) and search by model name or ID in the Benson menu. The picker shows interactive models with image input and tool calling. OpenRouter stores its key and selection separately from Custom.

> Tip: Create a self-signed code-signing certificate named `Benson Local Dev` in Keychain Access so `./scripts/build_app.sh` preserves macOS Accessibility, Screen Recording, and Keychain permissions across rebuilds. Without it, ad-hoc signing asks you to re-grant permissions after updates.

## License

- **Benson:** [MIT License](LICENSE)
- **FluidAudio:** Apache License 2.0 (`Resources/LICENSES/FLUIDAUDIO-LICENSE.txt`)
- **Earlybird-29M / Moonshine:** MIT License (`Resources/LICENSES/EARLYBIRD-LICENSE.txt`)
- **Darian Voice / CMU Dict:** MIT + BSD-2-Clause (`Resources/LICENSES/DARIAN-LICENSE.txt`)
- Optional runtime-downloaded models (**Parakeet Ultra** CC-BY-4.0, **Silero VAD**, **Smart Turn v3.2** BSD-2-Clause, **wespeaker_v2** CC BY 4.0, **LocalVQE** Apache License 2.0) are fetched on demand to local Application Support storage and are not bundled in this repository.
