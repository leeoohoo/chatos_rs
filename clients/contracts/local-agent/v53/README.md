# Local Agent Host protocol v53

The Rust Host, Swift connector and Windows TypeScript contract tests share the [v53 fixtures](fixtures/). Tauri imports the Rust protocol version. Health responses include the requested scheduler target alongside the maximum and effective worker counts. Missing admission and sync counters default to zero, and new work is accepted by default. The optional scheduler counter `memory_worker_errors` counts failures in the current Host process while processing the local outbox, reading its retry deadline or waiting for a revision. It excludes normal per-record retries. The worker retries infrastructure errors with a backoff from 100 ms to 5 s. Model and tool commits wake waiting scheduler workers so that newly unblocked Tasks can use free slots.

## Conversation history

Memory owns transcript pagination across devices. Omit `local_turn_ids` (or send null) for a transcript read. A failed request stays a failure. After an initial failure the user can request a local preview. Send `local_turn_ids: []` without a cursor for the latest complete SQLite Turns within the usual message budget. The same request supports live reconciliation. Nonempty IDs request specific local writebacks. Never page Memory with a local cursor or create a missing conversation from a local read.

The optional `pending_turn_ids` lists distinct Turns in a recent page with committed Memory outbox entries for the current account and conversation. An empty list means no pending entries were observed on that page. Absence gives no confirmation about sync. Older pages and targeted writebacks leave the last known recent-page status alone. A pending entry can finish while a page is in flight.

Label previews as local, including empty previews. Keep the preview on failure and offer a transcript retry. Local writebacks cannot end preview mode. When the first transcript succeeds, merge by Turn and message identity, prefer the Host projection for a complete Turn at equal revision, and start pagination from the Memory cursor. Reject responses from superseded accounts or conversations.

Use the returned `next_before_cursor` unchanged for earlier pages. A missing or null cursor ends pagination. Each Turn is anchored to its initial user message. A page can exceed the requested message count to keep its last Turn complete. Later callbacks still belong to the original Turn. Refresh changed Turns by ID. For a conversation-scoped Memory page, the Host requests `include_transcript`. A present `transcript_extras` array, including an empty one, completes that Turn's visible user messages and assistant callbacks alongside its initial user message and final answer. Merge pending local messages before deciding which synchronized records are absent. This prevents retired follow-ups from returning through the local cache.

If an older Memory service omits the array, the Host still loads process records where required and restores local follow-up user messages and attachments on older pages anchored to their initial message. This compatibility path requires a local copy to recover those follow-ups. These fields belong to the Memory API. Both native clients keep using the v53 history page.

A scoped Memory transcript and the v53 Host history page may include `unavailable_turn_ids`. A missing field is equivalent to an empty list. When an individual Turn cannot be decoded, the page omits that Turn and retains the original older cursor. The Host also marks Turns with unusable timestamps, attachment metadata or failed legacy process reads. A failure of the overall list request remains an error.

Keep previously rendered Turns when an incoming page reports them unavailable. Show a partial history notice, including on a page with zero readable Turns, and keep the earlier-page control when a cursor is present. Merge the unavailable IDs across accepted transcript pages. Clear each ID when a subsequent transcript returns the Turn successfully. Local live updates alone cannot confirm recovery. Do not synthesize messages or store the warning in the transcript.

The [shared presentation fixture](fixtures/conversation-presentation-success.json) captures the macOS behavior. `messages` retains all durable generations. Render all user messages and use `visible_replies` for the assistant timeline. An empty array means no assistant replies. Only earlier v53 hosts omit this field.

- The Host selects the highest ordinal per graph, then per main Run within each Turn. Independent task callbacks remain visible. Use `display_id` for the rendered identity and `message_id` to retrieve timestamps, attachments and metadata. An optional zero-based `task_index` identifies the source task in an expanded legacy graph.
- Use the projected `text` when present. A missing field reuses the original string content. Within one Turn, a live SQLite overlay replaces matching display IDs and matching nonempty `replacement_key` values as a batch, retaining other cached replies. Older pages with equal or lower revisions cannot replace that Turn.
- Across Turns, use storage ordinals if all messages have them. Otherwise sort by time, then storage ordinal with missing values last, keeping the input order for ties. An absent `metadata.ui_history_local_ordinal` uses the record ordinal, a string provides the SQLite ordinal and null indicates a Memory-only row.

The optional `task_graph_turn_ids` lists the Turns on this page with at least one local task for the requested owner and conversation. An empty array means none of these Turns has a graph. If the Host omits the field (older Host or failed lookup), use the original on-demand checks. Apply the observation only to accepted Turns. A later page or task event can supersede it even at the same conversation version. Keep this separate from the client's ability to display tasks.

The optional `active_task_turn_ids` is the subset of `task_graph_turn_ids` with unfinished tasks. Clients can use it to refresh live cards even when the notification policy suppresses start callbacks. An omitted field means the state is unknown. Live cards are transient UI and must never be persisted as messages.

For a version or resource binding, send `get_conversation_context` with `header_only: true`. The Host reads the owner's conversation record and returns the existing `conversation` result with empty `turns`, `messages` and `attachments`. Omit the flag to inspect Turn state. Earlier v53 Hosts ignore the flag and return all Turns. Verify the returned owner and conversation before using either response.

For a normal history page, the Host takes the conversation version and committed outbox snapshot before requesting Memory. It uses local Turns from the page overlays, including any that arrived during the remote read. Keep the earlier version so a concurrent change can still trigger a refresh.

## Event routing

Both `list_events` and `wait_events` support `payload_mode: "routing"`. The Host checks the Run owner and resolves conversation versions and missing main Run associations for the page in one batch. Full and process payloads remain unchanged. See the [shared routing fixture](fixtures/conversation-routing-success.json).

- Match the owner and conversation first. Take the maximum of the observed version and the matching numeric `payload.conversation_version` values on this page. Each value describes the conversation at read time and may include commits from later event pages.
- An explicit null version means the Host found no local conversation for that event. Empty pages and unrelated events can advance the cursor without a context read. A missing version field identifies an earlier Host. Use its context and known Run IDs for compatibility.
- For `history_refresh: "always"`, refresh the indicated `turn_id` even at the same version. This covers writebacks and terminal events from main Runs. Prefer the writeback target over the Run's own Turn.
- For `history_refresh: "if_changed"`, refresh only when the conversation version advanced. Coalesce requested Turn IDs. If any required target is missing, reconcile local history. An absent refresh hint on a versioned event skips the local history read.
- `conversation_change` identifies independent signals. A `transcript` signal refreshes Memory. A `prompt` signal updates input requests. A Task Run can supply `task_turn_id` for its source Turn before the client knows the Run ID. Invalidate that graph and any dependent graphs without requesting a local history refresh for progress alone.

## Task graph

Task records carry an optional `display_status` for queueing and follow-up review. Keep using `status` for scheduling. A ready Task with an active Run counts as progress in both the graph index and detail. A node may have a `latest_run` summary. The Task may retain `terminal_run_id` and `terminal_run_status` after `active_run_id` is cleared. Recovery and retry can create newer Runs for the same Task.

The [message graph fixture](fixtures/message-task-graph-success.json) also covers the optional node `presentation`. Use its `status` for the graph label and its `can_retry`, `can_cancel` and `can_force_restart` flags for manual actions. The flags apply to the current snapshot. Keep using task versions and the existing Host checks when submitting a command.

- Only a Run belonging to the node and matching its active or terminal Run ID supplies evidence. A valid acceptance report determines the outcome of a successful Run. An unstarted Task blocked by a prerequisite cannot be retried. A validated blocked delivery has its own label.
- A project write lock overrides the title. A paused or long-running tool alone never enables force restart. The graph summary preserves `reason_code` only for `execution_interrupted`.
- Older v53 hosts may omit the projection. Use the compatibility rules when it is absent or when a full Run read changes the evidence, including a selected historical Run. For a Run needing review without a terminal error, prefer a concrete tool or Run error over a generic reason.

### Project delivery and companion requests

Ship the connector and Host together for these additional v53 commands. All commands require the active `owner_user_id`.

- `get_conversation_snapshot` takes `conversation_id`, optional `include_message_count` (default false) and optional `message_id`. The `conversation_snapshot` result contains `snapshot.conversation` and the running `active_turn` or null. In the same read transaction it can return an exact `message_count` and one matching local user `message`. Missing messages and unrequested fields are null. Use this command for companion headers, polling and lost receipts. Read the transcript separately with `get_conversation_history`.
- For Task callbacks, read `metadata.task_runner_async.task_id` first and retain the older `metadata.task_id` fallback.
- `locate_task_message` accepts a local `conversation_id` and `message_id`. The `task_message_location` result contains `location.turn_id`, the Turn's original `user_message_id` and `is_project`. Use the original ID for `get_message_task_graph`, including when the selected message is a callback. Use embedded Run summaries for the list and load detailed evidence only for the selected Task.
- The optional `display_status` in `list_task_graphs` delivery rows includes follow-up and terminal acceptance blockers. The raw `status` remains the execution state.
- `list_task_reviews` takes a `project_id`, 1–256 `task_ids` and an exclusive `after_id` (initially zero). The `task_reviews` result contains up to 32 records ordered by ID in `page.reviews`. Continue with `page.next_after_id` until null.
- `review_task_delivery` takes a `project_id`, `task_id`, `expected_version`, `expected_review_id` (zero for no prior Host decision), `approved` and a nonempty `note` of at most 4000 Unicode scalar values. SQLite verifies both versions and the execution state and commits the review and retry receipt together. The `task_delivery_reviewed` result returns the persisted `review`. On conflict, reload before asking for a new decision.

SQLite v62 records companion changes in the same transaction as their user Message. Upgrade backfills matching project messages with `companion_review_task_id`. When merging the original desktop journal with Host history, keep the original position of an existing `wechat:<message_id>` entry and advance the Host cursor even for that duplicate. Team Todo decisions stay with their team data in the desktop store.

SQLite v63 isolates malformed outbox JSON in `local_memory_quarantine` and preserves the original payload locally. The tenant and source scoped `get_memory_sync_status` response reports `quarantined_count` (zero if absent on older hosts). These entries count as unsynced and require separate recovery. Valid JSON with an invalid record shape still follows the record retry policy. The synced history reserves space before completing a record so clock changes cannot prune its receipt mid-transaction.

SQLite v64 backfills one activity timestamp per project and graph. For `list_task_graphs` with `project_id`, scope `all` and no source filter, the Host selects the requested page by descending timestamp and graph ID before aggregating matching Tasks. The cursor and other filters retain their existing semantics.

### Timeline previews

macOS can use the page's availability directly. Windows also displays an attention label. For a Turn with tasks, send `get_message_task_graph` with `summary_only: true` to obtain a [compact response](fixtures/message-task-graph-summary-success.json). A visible task writeback or task event can prompt a lookup even when the page has no local graph yet. Ordinary Turns known to have no graph need no lookup.

The Host evaluates the same visible nodes and dependency rules for both responses. The preview includes distinct presentation statuses, the preferred selection, refresh policy, and the Run and Turn IDs used for event routing. A null `preferred_task_id` denotes an empty graph. Validate owner, conversation, Turn and original message before using the preview. Earlier v53 Hosts ignore the optional flag and return the full graph. Omit the flag to request the full graph when opening the inspector.

### Live graph refresh

The optional `refresh_policy` follows the macOS workspace. The client owns connection state, in-flight requests and the remaining retry count. Scope the cache by owner, conversation, Turn and original user message.

- With `has_active_tasks`, use `realtime_interval_ms` (60 seconds) as a safety check while receiving events. Use `fallback_interval_ms` (2 seconds) when disconnected. Stop periodic reads on completion. A later writeback can still invalidate that graph.
- Retry an explicitly empty, expected graph at `empty_retry_interval_ms` (600 ms), up to `empty_retry_limit` (three) times. A passive timeline probe can take its expectation from a visible reply with `expects_task_graph` or a Task event for the Turn. A missing graph alone does not start recovery.
- Preserve a populated graph through transient empty reads. Only an explicit user refresh resets recovery. If more events arrive during a read, apply one follow-up refresh. Discard responses from a previous session or selection.

### Inspector reads

Within a single workspace refresh, use the same scoped graph for the task list and the selected Task. Preserve an explicit selection when possible. For a new selection, follow the macOS order of first blocked Task, first current-message Task, then first node. Reuse detail only when the Task ID, version and linked Run still match. A failure to read the Run must not restore controls or evidence from a previous Run.

On macOS the reader expires on account reset. Historical Runs, other Turns and older event pages use fresh reads. On Windows the graph and detail travel together in the internal Tauri `load_task_inspector` response. The timeline probe and Run event pages remain separate. This optimization adds no Host command to v53.

## Task run evidence

A Task with `run_evidence_version: 1` supports `get_task_run_evidence`. Pass `owner_user_id` and the selected `run_id`. Verify that both `evidence.task_id` and `evidence.run_id` match the selection. Older v53 hosts omit the version and clients use the existing event page queries. The [source events](fixtures/task-run-evidence-source.json) and [expected response](fixtures/task-run-evidence-success.json) are shared by Rust and Swift tests.

This read uses the current Task configuration and the selected Run's events and terminal outcome. The Host checks ownership of both records. It processes up to ten ascending pages of 500 events per tool batch type, preserving changes across pages.

- Render `process_entries` in order. A successful append includes a timestamp and optional heading. A replacement supplies its text alone. Both replacement and clearing retain terminal checkpoints and requested inspections, whose localized descriptions come from the client.
- Render `acceptance.checks` in criterion order. The latest successful progress or outcome tool update wins per index. A valid final report overrides the indices it contains. Missing checks remain pending. The denominator `applicable` excludes non-applicable criteria.
- `capability_usage` counts requests, including calls still running. Each call takes its latest completion status and route. Only a matching capability disclosure resolves a plugin invocation. Entries are grouped by plugin, display name and status, then ordered by latest request time. The response excludes raw tool arguments and results. When a final outcome closed the Run directly, the Host reconstructs the missing completion summary from the recorded batch without writing new events.
- `review_error` is a fallback for Runs needing review without a terminal error. It uses the latest 20 events of each review and tool completion type, preferring concrete errors to generic reasons.
