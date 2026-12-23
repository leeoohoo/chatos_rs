# Reusing verified desktop workflows on macOS

Only use the advertised workflow tools. Before a repeated task, use `workflow_find` with an optional `kind` or public `id`. Inspect the known target, active revision, enabled state, steps and current screen. A name match alone cannot select a target. If there is no match, fall back to ordinary visual operation. Never run a different workflow as a workaround.

## Teaching and management

- Learn only when the user wants to remember this task. Choose a short public slug such as `catalog-update` for `id`. Never include an account, path, note name, secret or user text in it.
- Call `workflow_learn` with `action=start`, `kind` and `id`. To intentionally retrain an existing template include its active `revision`. Start in the correct app after any manual preparation.
- Use only the actions specified below. Inspect fresh screenshots and the exact terminal outcome. Only then call `workflow_learn` with `action=finish` and the same `id`. Use `action=discard` on interruption or uncertainty. A zero-action observation alone cannot teach a route. The draft expires after ten minutes.
- To inspect entry conditions without dispatching input, pass `inspect_only=true` to `workflow_run`. This only checks the current entry, never predicts that later steps will succeed.
- `workflow_manage` accepts `disable`, `enable`, `rollback` with a specific revision, or `delete` for one ID. Keep pending effects until verified. Memory-only mode lasts for this MCP process.
- Use the latest `observation_id` for every desktop call. Keep the target window fully visible on one display. Unexpected activity invalidates the run. If the plugin stops, inspect the current state with `observe_screen` before further input. Do not replay the segment.

## Visual navigation

Start with `kind=visual`, latest `observation_id` and `context` set to a unique public page heading. Verify the returned image. Demonstrate 1–4 contiguous successful `run_visual_steps` calls for reversible navigation or bounded scroll search, using each returned observation ID. Verify the reticle inside the intended list before scrolling. The template stores allowed navigation labels or scroll bounds. It omits literal receipt text.

To reuse, call `workflow_run` with `id`, `observation_id`, the same visible `context` and `destinations` containing one object per recorded segment. Supply a fresh exact `expect_text` in each object and `stop_on_text` wherever the step has `failureLine=true`. Only use a known non-sensitive receipt. Do not automate write actions, dialogs or general-purpose buttons in this mode.

## Obsidian

Start with `kind=obsidian`. Demonstrate or reuse through `workflow_run` with `id`, `observation_id` and `notes` containing `vault`, `folder`, `note` and `section`. Use exact visible text. The vault is pinned by a local digest. The folder and note must be identifiable in the visible tree and the requested section must be in view after opening the note. Inspect the content and summarize it yourself.

## Updating an existing marketplace plugin

Only the supported Chinese ChatOS admin catalog in Chrome is eligible. Require visible site and current account. Use the current trusted macOS build report for `plugin`, `version`, `platform`, `permissions` and full `sha256`. Supply the current `marketplace`, `publisher`, `account`, `channel` and host-provided `file_grant_id` in the same `build` object. For standalone local selection use an explicitly authorized canonical absolute `path` instead of a grant. Never invent a grant, approval, digest or expected permission. Keep the same build for all subsequent calls. Omit the file reference for read-only checks when necessary.

1. For publication inspect the complete versions list for that exact plugin. Use `workflow_verify` with `mode=precheck`, `build` and the latest observation. A missing line is insufficient to infer absence. Stop for partial lists, revoked versions, channel conflicts or an existing version. If it already matches, report the verified existing release. Check the list before starting the draft.
2. On the catalog or empty form, teach with `kind=release` or select the existing workflow. Call `workflow_run` with `id`, latest `observation_id`, `build` and explicit `goal` of `select`, `preview` or `publish`. Only selection occurs in this call. Check the file echo. End here for select-only tasks.
3. Uploading for analysis sends the package to the server. Only when authorized, with `externalAvailable=true`, call `workflow_upload` with the same `id`, identical `build`, current `observation_id` and the one-use `ticket` in the preceding result. Stop for a preview-only task.
4. Before publication, check account, marketplace, publisher, file, entire hash, permissions, release channel, visibility, license, redistribution and featured settings. Never inherit past authorization. Only if this task authorizes this exact effect and the host permits it, call `workflow_commit` with the new ticket, current observation, same ID and identical build. A ticket is a freshness guard, never consent. The host can require separate approval. Tickets expire after 90 seconds and intervening desktop calls invalidate them.
5. Verify the exact active release, channel and full digest. If acknowledgment is missing, use only read-only observation and `workflow_verify` in `receipt` mode on the version listing or `preview` mode on the matching preview. Never repeat an uncertain upload, submission or click. If evidence is incomplete report an unknown outcome. A preview or an existing release cannot teach an unobserved publication.
