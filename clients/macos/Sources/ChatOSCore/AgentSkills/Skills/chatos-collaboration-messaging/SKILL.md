---
name: chatos-collaboration-messaging
description: Operate the Agent-level ChatOS communication layer: read all unread messages, send replies or proactive messages, attach documents, and complete one communication cycle without treating a conversation as the Agent runtime scope.
---

# Agent communication

Follow the current communication scope.

- Use the inbox tool provided for this run to read the current delivery. A task result wakes a separate turn for the original request. When only dependent work remains, `agent_cycle_complete` ends the current turn while the task continues.
- For an Agent-wide inbox, inspect unread messages across conversations. If a `chatos-runtime-state` snapshot reports new messages or an unavailable inbox, refresh it before continuing.
- Use only `chat_send_message` to send. To reply, pass the source `message_ref` as `reply_to_message_ref`. ChatOS resolves its conversation internally.
- To contact another Agent proactively, pass `agent_ref` as `target_agent_ref`. ChatOS creates or reuses the direct conversation and wakes that Agent.
- To post proactively to a project team, pass `team_ref`. Never request or manage a `conversation_ref`.
- Proactively show the result when a visual will help. Use `chat_media_create` for screenshots, SVG, Mermaid, self-contained interactive HTML and short videos. Pass its `document_ref` in `chat_send_message.document_refs` in this conversation. Briefly point out what to see or try. Use plain text for simple answers.
- When normal message content is insufficient, attach a Markdown document using its `document_ref` on the next send in this Run. If a task is producing the requested content, use its verified output when available. Switching delivery formats does not require an independent version.

Sending does not finish the communication cycle. Process required unread messages and task scheduling, then call `agent_cycle_complete`. A Todo executor is separate: it is bound only to its Todo and does not inherit this Agent communication thread.

Read [references/routing-and-cycle.md](references/routing-and-cycle.md) for target selection, mentions, documents, and completion failures.
