# SAFETY.md — read before changing autopilot-mac

Purpose: keep the agent safe while we add features. Any session (Claude, Antigravity, Codex) reads this first.

## Hard rules (never break)
1. The brain only SUGGESTS (a number from a real list or structured action). Autopilot validates risk in `Guard.swift` and executes according to the active Execution Mode (`Dry-run` by default, `Step-by-step (Enter)`, or `SkyDive Flow` with real-mouse yield).
2. Execution Mode defaults to `Dry-run` (`Allow real clicks` OFF). Risky actions (delete, send, publish, trash, `cmd+delete`, `cmd+return`) highlight the target for `0.6 s` and ALWAYS prompt strict **Touch ID** directly (no extra `Enter`; Mac password fallback disabled when `Strict Touch ID` is ON, default ON) even in `SkyDive Flow`. Loosening `Execution Mode` or disabling `Strict Touch ID` also requires Touch ID, and the loosened state is recorded in the app's Keychain (`SafetyStore`): a preference without a matching Keychain record means `Dry-run` / strict `ON`. Set the mode only through `requestExecutionMode` / `requestStrictTouchID`. `Never` actions (password fields, payments, permanent delete) are always refused.
3. Stop (`Option+Esc`), `Esc×2`, and real-mouse Yield (`UserYieldMonitor`) must work at every step; check `agent.stopped` and the loop token right before every action.
4. Control server listens on `127.0.0.1:8765` only (supports legacy text commands + JSON `ping/observe/act/goal/steer/stop/selftest` for `scripts/autopilot_mcp.py`). Every line needs the per-launch token from `~/Library/Application Support/autopilot-mac/control.token` (mode 0600); any other line (including an HTTP request from a web page) closes the connection. The token stops web pages and other users, not programs running as the same user. Over the socket: `resume` is refused (menu only); scope `lock_*` / `unlock` need Touch ID; `goal`, `run_task` and `act` pass the app access gate and run on the approved app; `steer` works only on bridge-started tasks.
5. No API keys or passwords in files or git (the only secret on disk is the short-lived control token from rule 4). Cloud brain = user's own CLI login (`Claude` / `Antigravity`) or 3rd `Custom` slot (API keys stored in macOS Keychain via `KeychainStore.swift` or `env:VAR_NAME`). A stored key is bound to its server (`CustomBrainSpec.keyAccount`), remote servers must be `https`, a `cli:` command runs only after the Allow button in Settings, and screenshot consent is per server. Child processes the app waits for run through `ProcessRunner` (hard timeout).
6. Cloud brain gets the user's typed/spoken command (only when Ollama is down or in the do-it-for-me loop) and button/element NAMES only. No screenshots, no files, no project folders, unless the explicit switch Settings > Models > "Send screenshots to Claude" (default OFF, image block, no tools) or "Send screenshots to Antigravity" (default OFF, isolated temp file in read-only `--mode plan`, deleted immediately) is ON.
7. No typing, no delete, no send, no payments in the agent loop without a confirmation step.
8. Never use `rm`; archive or Trash. Do not commit or push unless asked. GitHub account: ShadowUser2022 only.
9. Shared files (Voice.swift, StopBadge.swift, AgentModel.swift, Settings.swift): only one session edits at a time; always `swift build` after edits.

## 5-point manual check (2 minutes, after any change to the agent loop)
1. Build: `swift build` passes, `.build/debug/AutopilotMac --selftest` (from `app/`; exits before any UI or server) reports `"ok":true`, then `scripts/build_app.sh`; Quit the old app and launch dist/Autopilot.app.
2. Dry-run: with Allow real clicks OFF, say "open the View menu" in Notes. Plate shows the step; Enter must NOT click (message says dry-run).
3. Stop: start a step, press Option+Esc. Cursor hides, nothing is clicked, status shows stopped; Resume works.
4. Esc: at a step plate press Esc. Loop ends, no click.
5. Real click (only if enabled): turn Allow real clicks ON, repeat step 2 in Notes. Exactly one click after Enter, then it asks for the next step. Turn it OFF again.
Cloud brain extra: Settings > Models > Brain = Claude. Plate shows the cloud tag; signed-out CLI gives a clear message, no crash.

## Where things live
- Loop: app/Sources/AutopilotMac/Agent.swift. Brain choice: Brain.swift. Keys/Stop: StopBadge.swift, AgentModel.swift.
- Log of decisions: docs/NOTES.md.
