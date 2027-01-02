---
name: skydive-desktop
description: Operate macOS desktop apps or draw visual pointer arrows on screen via Autopilot.app MCP tools with isolated per-task context, real-mouse yield, and Touch ID safety.
---

# SkyDive Desktop Control (`autopilot-skydive`)

Use this workflow whenever the user asks Antigravity to inspect, point at, or operate a native macOS application.

## 1. Preflight & Auto-Launch

1. Call `autopilot_status` first. The MCP bridge auto-launches `Autopilot.app` in the background (`open -g`) if it is not running yet. The bridge authenticates itself with the per-launch token in `~/Library/Application Support/autopilot-mac/control.token`; never talk to the port by hand or copy the token anywhere.
2. Check:
   - `axTrusted == true`: if `false`, tell the user to grant Accessibility to `Autopilot.app` in System Settings > Privacy & Security > Accessibility.
   - `executionMode`:
     - `dryRun`: previews cursor/actions without clicking or typing.
     - `stepByStep`: pauses for user `Enter` before each real action.
     - `skydiveFlow`: executes continuously, yields if the user moves their physical mouse, and pauses for `Touch ID` on risky actions.

## 2. Visual Pointer Arrow Callout (No Mouse Move)

When the user asks *"where is X?"* or *"point an arrow to X"* (visual guidance without clicking):
1. Call `autopilot_observe(app: "<App>")` to locate the element ID (`pick`) or coordinates.
2. Call `autopilot_annotate(pick: <id>, text: "<short label>", app: "<App>", seconds: 6.0)`.
3. Reply briefly confirming what the arrow is pointing at.

## 3. Multi-Step Desktop Tasks (Isolated Context)

Never flood the main chat with dozens of `observe` JSON payloads or step-by-step screenshots. Choose one of two isolated modes:

### Mode A: Zero-Config Antigravity Subagent (Works Out of the Box)
Invoke a `self` subagent with `Model: "flash"` and `Role: "SkyDive Desktop Pilot"`. Give it a self-contained brief containing:
- **Goal** (exact desired outcome)
- **Target App** (e.g. `"Safari"`, `"Finder"`, `"Notes"`)
- **Context** (filenames, URLs, or text needed for this single task)
- **Safety**: always pass `app: "<Target App>"` on `autopilot_observe`, `autopilot_som`, and `autopilot_act`; stop immediately if `dryRun`, `yielded`, `stopped`, or `declined` is returned; return ONLY a concise 3-line summary (`status`, `steps taken`, `result`) back to the main chat.

### Mode B: Autonomous `autopilot_run_task` (Uses Autopilot's Configured Brain)
Call `autopilot_run_task(goal, context, app, max_steps)` when the user wants Autopilot's own selected Brain (Claude CLI, Antigravity CLI, or Custom Ollama/API) to run the loop and return a single JSON summary.

## 4. Handling Interruptions Cleanly

- If `status` returns `"dry_run"`, tell the user what Autopilot would do and how to switch `Mode` in the menu bar (`Step-by-step` or `SkyDive Flow`).
- If `status` returns `"yielded"`, report that Autopilot paused because the user moved their mouse.
- If `status` returns `"stopped"`, stop immediately and report it. Only the user can resume, from the Autopilot menu bar; do not try to resume over the bridge.
- `goal`, `run_task` and `act` go through the same app access gate as `observe`. `steer` works only on a running task that was started over the bridge.

## 5. Window & App Scope Lock (`autopilot_scope`)

- **Preflight multi-app approval:** Whenever a task touches non-default or multiple macOS apps (e.g. `["Final Cut Pro", "Finder"]`), call `autopilot_scope(action: "preflight", apps: [...], grace_minutes: 60, reason: "...")` **once upfront** so the user confirms once with Touch ID instead of being interrupted mid-task.
- Use `autopilot_scope(action: "pick")` to open the native macOS `SCContentSharingPicker` (with the purple window-sharing indicator), or `lock_front` / `lock_app` to lock Autopilot strictly to a single window or app.
- `lock_front`, `lock_app` and `unlock` ask the user for Touch ID. If it is declined, do not retry; report it.
- Use `autopilot_scope(action: "status")` to inspect the active lock and `unlock` to return to full-Mac mode. Under a lock, `AX`, screenshots, clicks, and global shortcuts outside the locked target are blocked in code.

`autopilot_som(out: ...)` accepts only a `.jpg` / `.jpeg` path inside `~/Library/Application Support/autopilot-mac/som` (a bare file name goes there) or a temporary folder.

## 6. Background Safari JS, 5s Access Gate & Publishing Safety

- By default (`defaultSafariOnly: true`), when `ScopeLock` is unlocked, requests targeting `Safari` show a 5-second countdown HUD prompt (`Allow` / `Cancel`) and auto-continue into a `Safari` `ScopeLock` if the user does not respond within 5s; non-Safari apps require explicit Touch ID confirmation (never auto-approved).
- When targeting `Safari`, `Autopilot.app` inspects and operates web elements via its background `SafariBridge` without stealing window focus or moving the user's physical mouse (`auth`/payment pages and file inputs remain guarded).
- Never use `drag` to highlight or select text in background Safari (`SafariBridge` does not run drags in the background). Use `type` (replaces the field value) or `key` (`cmd+a`, `cmd+v`, `cmd+down`, `shift+down`, `delete`, etc.), and in Rich Text (`contenteditable`) composers such as Reddit switch to **Markdown** first (click `Aa` / formatting options -> `Switch to Markdown Editor`) so `type` sets the plain `<textarea>` cleanly in one step.
- Risky publishing steps highlight the target for `0.6s` and require strict **Touch ID**, with optional `Once` / `1m` / `15m` / `1h` / `Custom` publishing grace on the HUD or menu bar (`Publish Grace (Touch ID)`) scoped strictly to the target app PID and auto-revoked on screen lock/sleep/quit (never used for delete/trash, Terminal/Settings, or non-media files).
