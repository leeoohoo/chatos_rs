---
name: visual-computer-use
description: Route visible macOS and Windows automation through screenshot observation, pointer and keyboard interaction, application focus, and safety verification using the Visual Computer Use MCP.
metadata:
  chatos.role: router
  chatos.related-skills: "visual-observation-targeting,visual-pointer-keyboard,visual-application-focus,visual-safety-verification"
---

# Visual Computer Use

Use this plugin only when a purpose-built connector, API, or CLI cannot complete the task and visible local desktop interaction is genuinely required. The plugin exposes screenshots and public process metadata, not DOM, macOS Accessibility UI trees, or Windows UI Automation trees.

## Start

1. Call `check_permissions` before the first UI task.
2. Read the platform-specific result. On macOS, Screen Recording or Accessibility may require the user to grant access. On Windows, resolve interactive-desktop, capture, input, or Administrator/UIPI limitations reported by the tool. If the result requires user action, call `request_permissions` once and stop retries until that action is complete.
3. Call `observe_screen` and treat the returned screenshot plus `activeApplication` as the UI source of truth. For several steps in the same macOS area, consider `keep_live: true` and `max_image_width: 1400`. Keep screenshots enabled. The local stream expires after 30 idle seconds.

## Route the work

On macOS read [workflow instructions](references/workflows.md). Prefer one `workflow_run` without an ID for a known result. Supply current observation, workspace context, exact new outcome and fresh variables. For package updates or notes use the specialized bindings. On `demonstrate`, operate normally and check the automatic save status. Without a known goal, verify the final receipt using `wait_for_text`. Before sensitive tasks or if the user declines learning, disable automatic learning with `observe_screen(auto_learn=false)`. Never infer permission from a stored template.

- Activate `visual-observation-targeting` for screenshot regions, coordinate scaling, Retina/DPI or multiple-display mapping, and virtual-cursor targeting.
- Activate `visual-pointer-keyboard` for clicks, scrolling, typing, key chords, focus, and action recovery.
- Activate `visual-application-focus` for foreground identity, application activation, window transitions, and shortcuts.
- Activate `visual-safety-verification` before consequential external actions or whenever completion evidence matters.

Activate only the leaves needed by the current visible workflow. ChatOS associates each selected leaf with this router internally.

## Platform Skill protocol

Activate this router and the chosen leaf through the host's advertised Skill tools. Main Chat and Task Execution use `agent_skill_activate` with the exact catalog `skill_ref`; its result already lists declared references, so read only a relevant one with `agent_skill_read_resource`. If that result is unavailable after resume, activate the same exact ref again. Other host surfaces use their advertised tool names and schemas. ChatOS manages activation evidence; never invent it or call an unadvertised alias. Call Visual Computer Use tools with visible-action arguments only; never add user, project, workspace, device, session, activation, or authentication fields.

## MCP tool directory

- Workflows on macOS when advertised: use `workflow_find`, `workflow_learn` and `workflow_manage` with the safety skill. Use `workflow_run` with the pointer skill. The separate `workflow_upload`, `workflow_commit` and `workflow_verify` tools require the safety skill. Read the workflow instructions before use.

- Permissions: `check_permissions` reads current authorization; `request_permissions` opens the bounded native onboarding UI when authorization is missing.
- Observation and targeting: `observe_screen` captures current visible truth; `move_mouse` moves only the visible AI reticle and returns a verification screenshot.
- Pointer and keyboard: `click` acts at the verified reticle hotspot; `scroll` scrolls the targeted visible container; `type_text` enters Unicode text; `key_press` sends one key or chord. On macOS use `run_visual_steps` for a verified reversible path or scroll search, and `select_file` for an authorized local file in a focused, fully visible macOS Open panel. Verify the selection before any separate Open or upload action. Use `enter_file_path` only in a verified Go to Folder sheet with `filePickerPathReady=true`.
- Application focus: `active_application` reads public foreground-process identity and an available visible window title; `activate_application` launches or focuses an app and observes it; `list_shortcuts` reads known shortcuts for the active app. Follow the advertised tool schema exactly: macOS accepts either the exact visible `application` name of a running app or a known `bundle_identifier`, while Windows requires `application` and accepts a process name, executable, Shell application name, or path. On macOS, never send both identifiers.

Do not substitute one tool for another: `move_mouse` never clicks, an input event never proves success, and application identity never proves that the intended field or dialog is focused.

## Invariants

- Move and visually verify the AI cursor before every click on ordinary controls. For reversible tabs and sidebar links on macOS, follow the pointer skill's locally verified navigation workflow. When `visualStepsReady=true` and the exact destination line is known, prefer `run_visual_steps` and verify the final screenshot. Otherwise, when the screenshot offers `navigationLabelReady=true`, prefer one `click` with a supported visible `navigation_label` and the latest `observation_id`. For repeated visits use a listed `navigation_target`. Never use navigation shortcuts for consequential actions. An already known submenu that appears only after the first click can use the pointer skill's `navigation_next` checks.
- The cyan center of the blue-purple orbit reticle is the click hotspot; the physical system pointer is unrelated.
- Every action that can change layout or focus requires a fresh screenshot before the next target is chosen. Use the action's returned screenshot when it already shows the new state clearly. Call `observe_screen` again if the image is absent, stale, still loading, ambiguous, or too tightly cropped.
- Check `visualResponse.state` when present. `changed_stable` means only that pixels changed and settled. Confirm the actual target, focus and outcome. A loading indicator, caret or unrelated animation can also change pixels.
- For `unchanged`, `unstable`, or a missing screenshot after input, never replay the input. Call `observe_screen` on the area that should contain the outcome. A recheck that returns `unstable` keeps input blocked. With `observed_stable`, verify the actual receipt, content or focus. If still ambiguous, stop and report what is unconfirmed.
- On macOS, use `type_text` with `verify_field: true` for an empty, focused, non-sensitive single-line field. With `field_unconfirmed` or an interrupted local run, observe again without repeating any action.
- For a known final receipt in the same application, set `wait_for_text` on `click`, `key_press` or `type_text`. Use an exact, non-sensitive line expected to appear in the crop. Keep screenshots enabled. Never guess the wording.
- `text_visible` requires checking the receipt and its context. After `text_pending` or `text_unavailable`, use `observe_screen` without arguments to continue checking. Never replay an uncertain action or substitute a loading message or unrelated text.
- Never claim success from an input event alone.
