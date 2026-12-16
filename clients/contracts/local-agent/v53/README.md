# Local Agent Host protocol v53

The Rust Host, Swift connector and Windows TypeScript contract tests share the [v53 fixtures](fixtures/). Tauri imports the Rust protocol version. Health responses include the requested scheduler target alongside the maximum and effective worker counts. When admission or sync counters are absent, new work is accepted by default and both counters default to zero.

## Conversation history

Use the returned `next_before_cursor` unchanged for earlier pages. A missing or null cursor ends pagination. Each Turn is anchored to its initial user message. A page can exceed the requested message count to keep its last Turn complete. Later callbacks still belong to the original Turn. Refresh changed Turns by ID and merge messages by ID, preserving their ordinals.

## Task graph

A ready Task with an active Run counts as progress in both the graph index and detail. A node may have a `latest_run` summary. The Task may retain `terminal_run_id` and `terminal_run_status` after `active_run_id` is cleared. Recovery and retry can create newer Runs for the same Task.
