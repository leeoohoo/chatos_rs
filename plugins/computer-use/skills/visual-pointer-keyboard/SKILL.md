---
name: visual-pointer-keyboard
description: Perform verified macOS or Windows mouse, scroll, text, and keyboard actions through Visual Computer Use while preserving focus and avoiding blind action chains.
metadata:
  chatos.role: leaf
---

# Pointer and keyboard interaction

For each pointer target, use a fresh screenshot to locate the control, move, visually confirm the cyan hotspot, act, and verify the returned screenshot. Leave motion settings at their fast defaults unless slower visible movement is requested. Use `speed: "smooth"` for demonstrations.

- On macOS, pass the latest screenshot's `observationID` as `observation_id` on the next action. After `capture_after: false`, discard the old ID. If `windowSharingDisabled` is true, the screenshot may show pixels behind the active window. Never act through that window.
- For ordinary clicks, call `move_mouse` and verify the hotspot before every `click`. Reuse the same crop and image width. Each move authorizes one click call. Observing again or sending other real input invalidates the macOS target.
- On macOS, when the latest clear screenshot reports `navigationLabelReady=true` and you see a unique, supported sidebar link or top tab for reversible navigation, prefer one `click` with its exact `navigation_label` and `observation_id`. Omit coordinates, region and width. The plugin locates the label locally, moves the reticle, and checks a fresh image before a single left click. Inspect the returned image directly. If blocked, observe again and use ordinary targeting.
- On macOS only, add `navigation_next` to a label click for one known reversible submenu that appears only after the first click. Both labels must be distinct, supported and in the same language. Never guess a label. The plugin checks a settled intermediate image, the same foreground window, input counts and the new target before proceeding. Inspect the final image even when `navigationClicksPosted=2`. If interrupted, observe again without replaying either click.
- Never use a navigation shortcut for content in the page body, a dialog, a form, writing, uploading, publishing, sending, deletion, approval, payment or any other consequential action. A matching word alone is insufficient.
- For repeated reversible navigation on macOS, first verify each destination with `move_mouse`, then opt in with `remember_navigation: true` on the single left `click` with its latest `observation_id`. Leave 112 points on each side and 20 points above and below the hotspot. Include a recognizable label and keep the crop and width fixed.
- Only when the latest screenshot clearly shows the intended destination in `navigationTargets`, you may pass that exact point as `navigation_target` with the new `observation_id` to `click`. The plugin moves and visually checks the hotspot locally before one click. Verify each result. Never combine both options or use either for typing, writes, submissions, sending, deletion, approvals or any consequential action. If unavailable, use ordinary targeting. If blocked, observe again first.
- If the plugin reports that a click was blocked, call `observe_screen`, locate the control again, and move to verify it before clicking. The plugin checks the foreground process and pixels near the hotspot. Check the surrounding UI yourself.
- Use one left click by default. Double, right, or repeated clicks require visible justification.
- Before typing or sending a key, verify the intended window and focus in a screenshot. The plugin requires the foreground process from the last image, even with `capture_after: false`. It cannot detect a focus shift within the same app. If a previous click is unconfirmed, use `observe_screen` first. Never type based only on a pixel change or repeat a click because the first frame looked unchanged.
- `type_text` is a real write action and does not prove which field received text.
- On macOS, `type_text` targets the verified foreground process. If typing is interrupted, some text may already be present. Use `observe_screen` to check focus and content. Never replay the text blindly or fall back to individual key presses, which can trigger global shortcuts.
- On macOS, after visually verifying an Open panel, use `key_press` with `["/"]` and the latest `observation_id`. If the sheet is still opening, observe without replaying. Only when `filePickerPathReady=true` and the Go to Folder field visibly contains just `/`, call `enter_file_path` with the full absolute `path` and latest `observation_id`. This sends one system session input and never presses Return. Do not substitute `type_text` or individual keys. Verify the candidate even for `file_path_visible`. For `file_path_unconfirmed`, do not press Return or retype. Recheck visually, or cancel and select the file with the pointer.
- Use `key_press` for one key or chord. `capture_after: false` is only for deterministic intermediate keyboard steps after focus was just verified; the next state-changing step must produce a screenshot.
- Use platform-correct modifiers: macOS commonly uses `Command`, while Windows commonly uses `Control`. Prefer keys returned by `list_shortcuts`; do not blindly translate application-specific shortcuts.
- Move the cursor over the intended scroll container. Use moderate 200–500 pixel deltas, verify direction and progress, and stop when the target appears or content no longer moves.

After a modal, menu, autocomplete list, alert, navigation, or app activation, discard old coordinates. Inspect the action's screenshot first. Request another observation if the new state is unclear or has changed since capture. If an action is ambiguous, widen the observation and reacquire once rather than repeatedly clicking.

Read [interaction examples](references/examples.md) for focus and recovery patterns.
