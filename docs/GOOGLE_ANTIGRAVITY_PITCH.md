# Architecture Pitch: Native macOS Computer-Use for Google Antigravity

> [!IMPORTANT]
> **Proposal TL;DR:** A lightweight, motion-crafted macOS desktop runtime (`Autopilot.app` + `autopilot-skydive` plugin) that gives **Google Antigravity** safe, human-readable desktop hands and visual guidance—with **zero main-chat context bloat**, **real-mouse yield**, and **Touch ID** enforcement.

- 🟢 **Dual Visual Feedback (Motion-First):** Separates *teaching/guiding* (`autopilot_annotate`: curved vector pointer arrow + frosted caption pill) from *acting* (a glowing second orb cursor that glides across displays while the user's physical cursor remains free).
- 🟢 **Isolated Per-Task Context:** Multi-step UI loops run inside either a disposable `flash` subagent or `autopilot_run_task(goal, context, app)`, returning only a 3-line summary (`status`, `steps`, `result`) to the main Antigravity conversation.
- 🟢 **Bounded Hybrid Grounding:** Combines `2.5 s` / `650`-node macOS Accessibility + open `AXMenu` traversal with on-device Apple Vision OCR and in-memory `ScreenCaptureKit` Set-of-Marks (`[1..N]` badges), avoiding slow full-tree Electron hangs.
- 🟡 **Zero-Friction Distribution:** Packaged as a standard Antigravity plugin (`plugins/autopilot-skydive` — passes `agy plugin validate --strict` with 0 warnings) with background auto-launch (`open -g`) and Keychain-backed custom model support.
- 🔴 **Compiled Safety Boundaries (`Guard.swift`):** Risk is classified in Swift (never overridable by prompts): `Dry-run` default, `Esc×2` killswitch, `UserYieldMonitor` physical-mouse pause, `Touch ID` on destructive/send actions, and hard blocks on `AXSecureTextField` / payments.

<details>
<summary>🔄 End-to-End Sequence Diagram (Antigravity ↔ Autopilot.app)</summary>

```mermaid
sequenceDiagram
    participant U as User (Voice / Chat)
    participant A as Antigravity Main Chat
    participant S as Isolated Subagent (flash)
    participant M as autopilot_mcp.py (stdio)
    participant App as Autopilot.app (127.0.0.1:8765)

    U->>A: "Point to Export in Final Cut / Click Save in Notes"
    A->>S: Self-contained brief (Goal + Target App + Context)
    S->>M: autopilot_status() / autopilot_observe(app)
    M-->>App: Auto-launch (open -g) if closed + JSON over loopback
    App-->>S: Bounded AX + OCR items (or SoM JPEG in RAM)
    S->>M: autopilot_annotate() or autopilot_act(pick, action)
    App->>App: Guard.classifyAction() + UserYieldMonitor check
    App-->>S: {"ok": true, "executed": true}
    S-->>A: 3-line final summary (main chat stays clean)
```

</details>

<details>
<summary>⚡ Latency & Token Economics Design</summary>

1. **No Raw Pixel Guessing by Default:** Text-only `AX + OCR` lists keep most steps to compact JSON, reserving in-memory `1280px` Set-of-Marks JPEGs (`0.78` quality) for canvas/icon-heavy apps.
2. **Electron Hang Prevention:** `Agent.swift` caps Accessibility BFS at `650` nodes / `2.5 s` and skips closed `AXMenu` subtrees, preventing 30–50s IPC stalls on Electron apps while falling back to Vision OCR in `~0.3 s`.
3. **Target-App Focus Pinning:** Passing `app: "<Name>"` activates and pins the target `NSRunningApplication` before `observe` / `som` / `act`, preventing focus-stealing race conditions.

</details>

<details>
<summary>📁 Repository Module Map</summary>

- `app/Sources/AutopilotMac/Agent.swift` — Hybrid `AX + OCR + SoM` collector, 2-step AX snap, `annotateTarget`, `runExternalTask`.
- `app/Sources/AutopilotMac/ActionRunner.swift` — Multi-display Quartz coordinate mapping (`ScreenCoords`) + `CGEvent` injection tagged with `syntheticTag`.
- `app/Sources/AutopilotMac/Guard.swift` & `UserYieldMonitor.swift` — Deterministic risk tiers, `ExecutionMode`, `Touch ID`, and physical-mouse yield.
- `app/Sources/AutopilotMac/AgentModel.swift` & `ControlServer.swift` — Glowing orb cursor, curved pointer callout layers, and loopback JSON server.
- `app/Sources/AutopilotMac/BrainProvider.swift` & `KeychainStore.swift` — 3-slot brain abstraction (`Claude`, `Antigravity`, 1-line `Custom` with Keychain).
- `plugins/autopilot-skydive/` & `scripts/autopilot_mcp.py` — Antigravity plugin bundle (`plugin.json`, `mcp_config.json`, `AGENTS.md`, `SKILL.md`) and MCP stdio bridge.

</details>
