---
name: chatos-terminal-process-observation
description: Observe ChatOS terminal processes and logs without mutating them. Use to list processes, poll incremental output, page logs, inspect recent terminal history, or wait briefly for a known process.
---

# Terminal process observation

Choose the least expensive observation that answers the current question:

- `process_list` discovers known project processes; include exited entries only when history matters.
- Agent task results may include managed services from earlier runs in the same conversation and project. Entries with has_session=false provide status and approved termination only. Do not assume their logs or stdin are available.
- For verified_history entries, check listening_ports and group_size before acting. Stopping an entry affects the whole group. Keep groups containing any service the user wants to preserve.
- `process_poll` is the default for incremental progress and status of a known `terminal_id`.
- `process_log` pages retained output when exact earlier context is needed.
- `get_recent_logs` summarizes recent project terminal activity when no process ID is available.
- `process_wait` is for a bounded wait on a known process, not an open-ended substitute for progress polling.

Track offsets or incremental cursors returned by the tool so the same output is not repeatedly loaded into model context. Use short, purposeful observation intervals and stop when the next decision does not depend on new output. Distinguish running, exited successfully, exited with failure, timed out, and killed states.

Silence is not completion. Conversely, repeated unchanged polls are not progress: investigate whether the process is legitimately quiet, blocked for input, hung, or already detached before continuing to wait.

In a Task Run, `process_wait` can return `wait_status: checkpoint` or `inspection_requested` with a live process. Review its purpose, output, and last confirmed work. For commands you wrote, inspect the script and any durable logs or reports to locate the current stage. Continue observing the same process if the work is healthy. If you find a defect, use the existing evidence to decide which unfinished stage can be corrected and resumed. Review any unconfirmed effects before starting another mutation, and use the existing approval flow for a command that stops a process or makes changes.

Read [references/scenarios.md](references/scenarios.md) for long builds, quiet services, missing process IDs, truncated logs, and stalled-process examples.
