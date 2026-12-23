---
name: visual-safety-verification
description: Verify visible outcomes and apply authorization boundaries before consequential Visual Computer Use actions on the user's real desktop.
metadata:
  chatos.role: leaf
---

# Safety and verification

For the macOS workflow tools, read the router's workflow reference. Use the current goal and fresh bindings for automatic matching. Before sensitive or private work or if learning is unwanted use `observe_screen(auto_learn=false)`. Use `workflow_find` for inspection and `workflow_learn` or `workflow_manage` for requested manual changes. A failed save does not invalidate an input receipt. Never replay to repair a missing template. For a new `task`, audit each proposed click against the actual demonstration. Include only reversible navigation in `reversible`. Checkpoints require current authority. Require a new, independent business result on screen before saving or reporting success. Treat `workflow_upload` and `workflow_commit` as separate external effects, each requiring current authority. Use `workflow_verify` for read-only reconciliation. Never replace a blocked workflow effect with a manual retry.

Computer-use events affect the user's real desktop. Inspection or navigation does not authorize a materially different mutation.

Before sending or publishing content, purchase, deletion, permission change, credential submission, account change, installation, or another hard-to-reverse action:

1. Observe the exact target and foreground application.
2. Confirm the intended effect, recipient, scope, and irreversible details visible on screen.
3. Obtain any confirmation required by the host or user.
4. Perform one bounded action. When the UI has a known in-app receipt, include its exact line as `wait_for_text`. Keep the control and receipt area in the capture. Omit this field for unknown, dynamic, sensitive or cross-application outcomes.
5. Verify the resulting visible state or use a more authoritative read-only check.

A macOS `select_file` receipt establishes selection in the Open panel only. Verify the actual file, destination and approval before opening or uploading. On a failed selection, observe the current panel without repeating input or pressing Return.

A stable loading screen does not establish completion. If the receipt is pending or recognition fails after input, use `observe_screen` without arguments to check again. If another terminal outcome such as an explicit failure appears, verify that exact line with `observe_screen` and `wait_for_text`. Stop if the outcome remains ambiguous.

A message bubble can show your text even when sending failed. On macOS, `text_echo` requires a read-only `observe_screen` check. Inspect the recipient, the status beside the bubble, errors, red exclamation marks and sign-in prompts. Never infer delivery from a cleared draft or repeated text. Do not resend automatically.

Do not expose screenshot contents, credentials, tokens, personal data, or clipboard data beyond the task. If the visible UI cannot support a reliable next action, stop with the last confirmed state and the smallest needed user intervention.

Read [verification examples](references/examples.md) before consequential actions.
