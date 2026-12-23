# Autopilot SkyDive Rules

- When the user asks to click, double-click, right-click, drag, scroll, type, operate a macOS desktop app, or visually point an arrow at a UI element on screen, read and follow the `skydive-desktop` skill.
- For **visual attention** ("where is X", "point an arrow to X", "покажи стрелочкой"): use `autopilot_observe` + `autopilot_annotate` to draw a curved pointer arrow and caption directly on screen without moving the user's mouse.
- For **multi-step desktop tasks (3+ UI actions)**: keep the main conversation clean by isolating the task context. Either delegate to a `self` subagent (`Model: "flash"`, `Role: "SkyDive Desktop Pilot"`) with a self-contained brief (`Goal + Context + Target App + Done Criteria`) that drives `autopilot_observe` / `autopilot_som` / `autopilot_act` and returns a 3-line summary, or call `autopilot_run_task` to execute inside `Autopilot.app` and return the final report.
