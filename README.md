**English** · [Українська](README.uk.md) · [Architecture Pitch for Google Antigravity](docs/GOOGLE_ANTIGRAVITY_PITCH.md)

# Autopilot SkyDive — Open-Source macOS Desktop Agent for Google Antigravity

> [!IMPORTANT]
> **TL;DR:** Motion-crafted, native Swift macOS computer-use agent (`v0.4` open prototype) with a **glowing second cursor**, **curved vector pointer-arrow callouts**, **Set-of-Marks (`AX + Vision OCR`)** grounding, **Touch ID** safety, and a drop-in **Google Antigravity** plugin. Free (`MIT`), model-agnostic, and runs on **macOS 13+** worldwide (no \$200/mo lock-in, no regional blocks).

- 🟢 **Dual Visual Layer (Act + Teach):** A glowing second orb cursor glides across displays without stealing your physical mouse, while non-intrusive curved pointer arrows with captions (`autopilot_annotate`) highlight UI elements without clicking.
- 🟢 **Native Google Antigravity Plugin (`plugins/autopilot-skydive`):** Auto-launches `Autopilot.app` (`open -g`), isolates multi-step desktop tasks inside a disposable subagent or `autopilot_run_task` loop, and returns a clean 3-line summary to your main chat.
- 🟢 **3 Pluggable Brain Slots:** `1. Claude CLI` (subscription) · `2. Antigravity CLI` (subscription) · `3. Custom (1-line)` for free local `ollama:qwen2.5vl:7b`, OpenAI-compatible APIs (`OpenRouter / Gemini / OpenAI` with keys in **macOS Keychain**), or any CLI.
- 🟡 **Human Priority (`UserYieldMonitor`):** In `SkyDive Flow` mode, moving your real mouse or trackpad immediately pauses the agent; speak or type mid-task to steer it live.
- 🔴 **Deterministic Swift Safety Gate (`Guard.swift`):** Defaults to `Dry-run`; `Esc×2` / `⌥ Esc` instant killswitch; `Touch ID` required on risky actions (`delete`, `send`, `publish`, `trash`); passwords and payments blocked in code.

## Prerequisites

The app builds without these, but voice and the default (local) brain do not work until they are installed.

- **Xcode Command Line Tools** (`xcode-select --install`) and `python3` for the MCP bridge.
- **Voice:** [whisper.cpp](https://github.com/ggml-org/whisper.cpp) built in `~/whisper.cpp` with the `small` model (needs `brew install cmake`):
  ```bash
  git clone https://github.com/ggml-org/whisper.cpp ~/whisper.cpp
  cd ~/whisper.cpp && cmake -B build && cmake --build build -j --config Release
  sh ./models/download-ggml-model.sh small
  ```
- **Default local brain:** [Ollama](https://ollama.com) (`brew install ollama`) with `ollama pull llama3.1:8b-instruct-q8_0` (commands) and `ollama pull qwen2.5vl:3b` (screen questions). Not needed if you pick Claude, Antigravity or a Custom API in **Settings > Models**.

## 1-Minute Quick Start (macOS 13+)

```bash
git clone https://github.com/ShadowUser2022/autopilot-mac.git
cd autopilot-mac
chmod +x scripts/install.sh
./scripts/install.sh
```

1. Open `dist/Autopilot.app` and grant **Accessibility** and **Screen Recording** in **System Settings > Privacy & Security**.
2. In the menu bar icon (`◎`) -> **Mode**, choose `Dry-run (preview)` (default), `Step-by-step (Enter)`, or `SkyDive Flow`.
3. Prompt **Antigravity** (*"Point an arrow to the Export button"* or *"In Safari, open Downloads"*) or use standalone voice/text (`⌥ Space` / `⌥ Return`).

<details>
<summary>🏗️ Architecture & Context-Isolated Antigravity Flow</summary>

1. **Main Chat Stays Clean:** Antigravity delegates desktop work to a disposable `flash` subagent (or calls `autopilot_run_task(goal, context, app)`), keeping raw Accessibility trees and screenshots out of your main conversation.
2. **Loopback Bridge (`127.0.0.1:8765`):** `scripts/autopilot_mcp.py` speaks newline-delimited JSON over loopback (authenticated with a per-launch token file, mode 0600) to `ControlServer.swift` and auto-launches `Autopilot.app` via `open -g` if needed.
3. **Hybrid Grounding (`Agent.swift`):** Bounded `2.5 s` / `650`-node Accessibility + open `AXMenu` traversal, merged with on-device Apple Vision OCR and in-memory `ScreenCaptureKit` Set-of-Marks (`[1..N]` cyan boxes).
4. **Full Hands (`ActionRunner.swift`):** `click`, `double_click`, `right_click`, `hover`, `drag`, `scroll`, Unicode `type`, and `key` combos tagged with `syntheticTag` (`0x4150_4D43`) so `UserYieldMonitor` never confuses agent moves with your hand.

</details>

<details>
<summary>🧰 7 MCP Tools Reference (autopilot-skydive)</summary>

- `autopilot_status` — Check status, active brain slot, `axTrusted` / `screenAccess`, and `executionMode` (auto-launches `Autopilot.app` if not running).
- `autopilot_observe` — Read clickable Accessibility and Vision OCR UI elements of the target macOS app (`app` optional) with numeric IDs and coordinates.
- `autopilot_som` — Capture a Set-of-Marks (`[1..N]`) annotated JPEG in memory and flash live cyan boxes on screen for `4.5 s`.
- `autopilot_annotate` — Draw a glowing curved pointer arrow, target frame, and caption pill on screen (`x, y` or `pick`) without moving the mouse.
- `autopilot_act` — Execute `click`, `double_click`, `right_click`, `hover`, `drag`, `scroll`, `type`, or `key` through `Guard.swift` and the active `ExecutionMode`.
- `autopilot_run_task` — Run a multi-step UI goal inside `Autopilot.app` with isolated per-task `context` and pinned `app`, returning a single JSON summary.
- `autopilot_stop` — Immediately halt execution, clear overlays, and hide the cursor.

</details>

<details>
<summary>🧠 3 Brain Slots & One-Line Custom Examples</summary>

Configure in **Settings > Models** (`Claude`, `Antigravity`, or `Custom`) and verify with the built-in **Test** button:

- **Local Ollama (free, private):** `ollama:qwen2.5vl:7b`
- **OpenRouter / Cloud API (key stored in macOS Keychain):** `https://openrouter.ai/api/v1 | google/gemini-2.5-flash`
- **Local OpenAI-compatible server (LM Studio / vLLM):** `http://127.0.0.1:1234/v1 | qwen2.5-vl-7b`
- **Custom env variable API:** `https://api.openai.com/v1 | gpt-4.1-mini | env:OPENAI_API_KEY`
- **Custom CLI subscription:** `cli: codex exec --skip-git-repo-check`

API keys are stored only in **macOS Keychain** (`KeychainStore.swift`) or `env:VAR_NAME`, never in `settings.json` or git.

- A Keychain key is tied to the server it was saved for (scheme, host, port). A key saved by an earlier version is used only after you press **Use saved key** in Settings.
- Remote servers must use `https://`; plain `http://` works only for `127.0.0.1` / `localhost`.
- A `cli:` command runs only after you press **Allow** for it in Settings.

</details>

<details>
<summary>🧪 Build From Source & Safety Verification</summary>

```bash
./scripts/build_app.sh
~/.local/bin/autopilot-mcp status
~/.local/bin/autopilot-mcp selftest
agy plugin validate plugins/autopilot-skydive --strict
```

</details>

---
Created by **Anatolii Petrov** (Motion Designer & Technical Artist · Ukraine) · [MIT License](LICENSE)
