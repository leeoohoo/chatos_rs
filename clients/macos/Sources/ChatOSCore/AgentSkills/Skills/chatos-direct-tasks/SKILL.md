---
name: chatos-direct-tasks
description: Delegate work in an Agent private chat, check progress, and continue the original task when needed. The task runs independently and its result wakes the Agent.
---

# Private chat tasks

Choose the work by the outcome the user expects. Answer questions directly when the available evidence is sufficient. For work that needs sustained execution, use `agent_project_start_task`. Each call creates a new task. Give it the intended outcome, relevant context, constraints, delivery location and checks. Keep optional methods separate. Bind one selected project with `project_slot` when needed. Omit the slot without a project. Request write access only for authorized changes. Use `remote_target` only for the user's specified saved target.

Compare each outstanding part of the request with what the task already covers. A queued or running task owns its assigned work. A different way of presenting the same result still depends on that result. Continue independent work and answer separate questions as appropriate.

Read the returned `task_ref` and status. With `result_delivery=automatic_wake`, the app will wake you with the result. If the remaining work depends on it, give a brief update when useful and finish this turn with `agent_cycle_complete`. This leaves the task running and lets the user continue chatting. Avoid polling.

For progress or a follow-up, check `agent_project_get_task` using the original reference. A result wake refers to the original request. Check later corrections, verify the actual output and use it for delivery with `chat_send_message`. Report any remaining gap. If a stopped attempt is retryable and there is a new approach or new user input, use `agent_project_retry_task` with the latest version. Respect stops, authorization and uncertain side effects.
