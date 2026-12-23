# Reusing verified desktop workflows on macOS

Only use advertised tools. A stored route never authorizes an action. Use the latest observation ID throughout. Automatic learning is on by default. Before sensitive work or if learning is unwanted, call `observe_screen` with `auto_learn=false` to clear the automatic trace and turn learning off for this worker. Passing true starts fresh unless disabled by configuration. Never teach authentication, credentials or secrets.

## Automatic matching and saving

For a known goal in a fully visible workspace, prefer one `workflow_run` without an ID. Supply the exact unique visible workspace line, expected new result line and any fresh values under public variable names. The worker cannot read the main conversation. Use the specialized bindings below for supported releases and notes.

```json
{"observation_id":"<latest>","context":"Research Library","expect_text":"Report for A17","variables":{"item_code":"A17"}}
```

- On `autoWorkflow=matched`, inspect the fresh image and `workflowReport`. It may have stopped at a checkpoint. For continuation use the returned ID, resume token and original bindings as described below. Never assume the entire task completed.
- On `demonstrate`, no input was sent. Use ordinary tools with current observation IDs. The plugin checks the declared goal and saves on a new, unique, independently verified result. No separate start, finish or find call is needed. For subsequent runs replace A17 in both places.
- If the expected result is unknown at entry, use ordinary tools. Keep the full foreground window and a single clear workspace heading in view. Verify the final exact line via `wait_for_text` on the last action or on a read-only observation. A verified intermediate text goal can end a passive trace. Declare the final goal up front for multi-stage receipt checks. Only use `remember_navigation=true` for visually reviewed reversible clicks, without a simultaneous text expectation.
- A passive trace expires after 90 seconds without another action or ten minutes total. Use `observe_screen(auto_learn=true)` when starting a different task. Tracking or candidates alone prove nothing. A new observation can suggest slot names for the same app. Check the exact goal and scope before use. After interruption inspect without repeating.
- Check `autoWorkflow` and `persistent`. Only saved or already_saved with persistent true confirms cross-worker availability. A conflict, failed save or missing evidence never means input should be repeated. Use `workflow_find` to inspect slots, revisions, storage and verified run counts. Use explicit teaching for intentionally changing a workflow. Deleting an automatic workflow retains its opaque ID to prevent silent relearning.

## Manual teaching and management

- Learn only when the user wants to remember this task. Choose a short public slug such as `catalog-update` for `id`. Never include an account, path, note name, secret or user text in it.
- Call `workflow_learn` with `action=start`, `kind` and `id`. To intentionally retrain an existing template include its active `revision`. Start in the correct app after any manual preparation.
- Use only the actions specified below. Inspect fresh screenshots and the exact terminal outcome. Only then call `workflow_learn` with `action=finish` and the same `id`. Use `action=discard` on interruption or uncertainty. A zero-action observation alone cannot teach a route. The draft expires after ten minutes.
- To inspect entry conditions without dispatching input, pass `inspect_only=true` to `workflow_run`. This only checks the current entry, never predicts that later steps will succeed.
- `workflow_manage` accepts `disable`, `enable`, `rollback` with a specific revision, or `delete` for one ID. Keep pending effects until verified. Memory-only mode lasts for this MCP process.
- Use the latest `observation_id` for every desktop call. Keep the target window fully visible on one display. Unexpected activity invalidates the run. If the plugin stops, inspect the current state with `observe_screen` before further input. Do not replay the segment.

## Learning an unfamiliar task

Use `kind=task` by default for a new business process. No advance list of steps is needed. Follow the specialized instructions below when the exact release workflow applies. Do not use task learning to bypass its checks.

1. After login and any manual preparation, start with `workflow_learn`, `action=start`, a public `id`, the latest `observation_id` and `context` set to a unique stable public line identifying this workspace or site. Verify the returned image. Stay inside an unobscured window on one display. Never teach authentication, secrets or sensitive data.
2. Do the requested task normally using ordinary tools. Pass the latest observation ID for each action, keep capture enabled and visually verify each result. For teaching prefer individual clicks after checking the reticle on the text itself. When known, supply `wait_for_text` for an exact new result. Use `verify_field` for an empty, already focused, non-sensitive single-line field. Recheck uncertain results read-only. Moves and observations do not count as actions. Discard on interference or failure.
3. Once the intended result is visible, use `workflow_learn` with `action=review`, the same ID, latest observation ID and `expect_text` set to an exact new terminal line independent of any typed echo. An already verified final text expectation can supply this line. Check the proposed modes, action numbers and slot dependencies. Review is optional and saves nothing. The tool does not return OCR transcripts.
4. Use `action=finish` with the same evidence. Include `reversible` as an array of **1-based original action numbers**, following `firstAction` in the preview. Include only single clicks you verified as reversible navigation. Never include edits, confirmations, submissions, downloads, deletions, payments, permission changes or external effects. An already verified navigation label or explicit remembered navigation can be recognized directly. The plugin can still demote a click to a checkpoint.
5. Inputs, linked item names, shared reference numbers and filename echoes can generate slots automatically. Use `variables` on review and finish to give values meaningful public names or identify additional changing values. Supply the demonstrated values, with one name per distinct value. Use only identifiers like `region_code` and never include secrets in names. A second demonstration with the active revision can reveal a changed item when the surrounding steps and receipt agree. Stable captions stay pinned. If meanings or evidence are unclear, retain checkpoints or discard.

For example, if action 1 revealed a list and action 2 opened item A17 with a new result, a possible finish call is

```json
{"action":"finish","id":"item-lookup","observation_id":"<latest>","expect_text":"Details for A17","variables":{"item_code":"A17"},"reversible":[1,2]}
```

To reuse, inspect `workflow_find` and match the task, app, scope, roles and intended depth. Use only fresh data from this request. Supply the slot names returned by the plugin. The start context is checked against the current window automatically. A repeated control must still belong to the same unambiguous row. Set `through` to the last authorized **step** (1-based) to stop early. When limiting the run, bind just the slots used through that step. Stopping a prefix proves only that prefix.

```json
{"id":"item-lookup","observation_id":"<latest>","variables":{"item_code":"B23"}}
```

- A demonstrated `select_file` counts as one ordinary action. It binds a path slot and remains a checkpoint. Verify authority for this file and the focused Open panel before calling it once. Keep the original resume token. Check the returned selection before any separate Open action.
- Only when the very next step is `field`, visually confirm focus, emptiness and the correct non-sensitive single-line field. Supply a fresh tight `field` object with global point `x`, `y`, `width` and `height`. It must be next to the same left-hand label. The plugin verifies emptiness and the exact new echo. Never reuse an old crop. Without this argument, handle the field as a checkpoint with `type_text` and `verify_field`.
- At a checkpoint read the current image, check the target and the user's authority afresh. Reconcile each indicated action using the ordinary tool once and verify each result. Never infer a shortcut, recipient, file or authorization from the template. A checkpoint does not mean that anything has been submitted. If the task does not authorize the effect, stop.
- When the outcome is known, call `workflow_run` with the latest observation ID, same ID, variables and limit, plus the returned `resume` token. At a segment boundary with no pending events, just resume. Tokens last three minutes within this process. An expired, failed or uncertain action requires read-only reconciliation. Never restart or skip a step.
- Report what was verified visually. A matching line alone cannot establish server-side success. Do not promise unattended completion for applications with ambiguous controls, unsupported languages, protected content or results without a unique visible receipt.

## Visual navigation

Start with `kind=visual`, latest `observation_id` and `context` set to a unique public page heading. Verify the returned image. Demonstrate 1–4 contiguous successful `run_visual_steps` calls for reversible navigation or bounded scroll search, using each returned observation ID. Verify the reticle inside the intended list before scrolling. The template stores allowed navigation labels or scroll bounds. It omits literal receipt text.

To reuse, call `workflow_run` with `id`, `observation_id`, the same visible `context` and `destinations` containing one object per recorded segment. Supply a fresh exact `expect_text` in each object and `stop_on_text` wherever the step has `failureLine=true`. Only use a known non-sensitive receipt. Do not automate write actions, dialogs or general-purpose buttons in this mode.

## Obsidian

Call `workflow_run` with `observation_id` and `notes` containing `vault`, `folder`, `note` and `section`. Use exact visible text. The vault is pinned by a local digest. The folder and note must be identifiable in the visible tree and the requested section must be in view after opening the note. Inspect the content and summarize it yourself.

## Updating an existing marketplace plugin

Only the supported Chinese ChatOS admin catalog in Chrome is eligible. Require visible site and current account. Use the current trusted macOS build report for `plugin`, `version`, `platform`, `permissions` and full `sha256`. Supply the current `marketplace`, `publisher`, `account`, `channel` and host-provided `file_grant_id` in the same `build` object. For standalone local selection use an explicitly authorized canonical absolute `path` instead of a grant. Never invent a grant, approval, digest or expected permission. Keep the same build for all subsequent calls. Omit the file reference for read-only checks when necessary.

1. For publication inspect the complete versions list for that exact plugin. Use `workflow_verify` with `mode=precheck`, `build` and the latest observation. A missing line is insufficient to infer absence. Stop for partial lists, revoked versions, channel conflicts or an existing version. If it already matches, report the verified existing release. Check the list before starting the draft.
2. On the catalog or empty form, call `workflow_run` without an ID, with latest `observation_id`, `build` and explicit `goal` of `select`, `preview` or `publish`. Standalone workers use `select` only. Check the file echo. A selection-only template cannot authorize further steps. In a managed session use the returned ID for the next approved tool. Never claim a verified upload or release from selection alone.
3. Uploading for analysis sends the package to the server. Only when authorized, with `externalAvailable=true`, call `workflow_upload` with the same `id`, identical `build`, current `observation_id` and the one-use `ticket` in the preceding result. Stop for a preview-only task.
4. Before publication, check account, marketplace, publisher, file, entire hash, permissions, release channel, visibility, license, redistribution and featured settings. Never inherit past authorization. Only if this task authorizes this exact effect and the host permits it, call `workflow_commit` with the new ticket, current observation, same ID and identical build. A ticket is a freshness guard, never consent. The host can require separate approval. Tickets expire after 90 seconds and intervening desktop calls invalidate them.
5. Verify the exact active release, channel and full digest. If acknowledgment is missing, use only read-only observation and `workflow_verify` in `receipt` mode on the version listing or `preview` mode on the matching preview. Never repeat an uncertain upload, submission or click. If evidence is incomplete report an unknown outcome. A preview or an existing release cannot teach an unobserved publication.
