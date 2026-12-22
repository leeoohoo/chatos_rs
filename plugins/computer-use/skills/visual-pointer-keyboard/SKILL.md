---
name: visual-pointer-keyboard
description: Perform verified macOS or Windows mouse, scroll, text, and keyboard actions through Visual Computer Use while preserving focus and avoiding blind action chains.
metadata:
  chatos.role: leaf
---

# Pointer and keyboard interaction

For each pointer target, use a fresh screenshot to locate the control, move, visually confirm the cyan hotspot, act, and verify the returned screenshot. Leave motion settings at their fast defaults unless slower visible movement is requested. Use `speed: "smooth"` for demonstrations.

- On macOS, pass the latest screenshot's `observationID` as `observation_id` on the next action. After `capture_after: false`, discard the old ID. If `windowSharingDisabled` is true, the screenshot may show pixels behind the active window. Never act through that window.
- Before every `click`, call `move_mouse` and verify the hotspot. Reuse the same crop and image width. Each move authorizes one click call. Observing again or sending other real input invalidates the macOS target.
- If the plugin reports that a click was blocked, call `observe_screen`, locate the control again, and move to verify it before clicking. The plugin checks the foreground process and pixels near the hotspot. Check the surrounding UI yourself.
- Use one left click by default. Double, right, or repeated clicks require visible justification.
- Before typing or sending a key, verify the intended window and focus in a screenshot. The plugin requires the foreground process from the last image, even with `capture_after: false`. It cannot detect a focus shift within the same app. If a previous click is unconfirmed, use `observe_screen` first. Never type based only on a pixel change or repeat a click because the first frame looked unchanged.
- `type_text` is a real write action and does not prove which field received text.
- Use `key_press` for one key or chord. `capture_after: false` is only for deterministic intermediate keyboard steps after focus was just verified; the next state-changing step must produce a screenshot.
- Use platform-correct modifiers: macOS commonly uses `Command`, while Windows commonly uses `Control`. Prefer keys returned by `list_shortcuts`; do not blindly translate application-specific shortcuts.
- Move the cursor over the intended scroll container. Use moderate 200–500 pixel deltas, verify direction and progress, and stop when the target appears or content no longer moves.

After a modal, menu, autocomplete list, alert, navigation, or app activation, discard old coordinates. Inspect the action's screenshot first. Request another observation if the new state is unclear or has changed since capture. If an action is ambiguous, widen the observation and reacquire once rather than repeatedly clicking.

Read [interaction examples](references/examples.md) for focus and recovery patterns.
