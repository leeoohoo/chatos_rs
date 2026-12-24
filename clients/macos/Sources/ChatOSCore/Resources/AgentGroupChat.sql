CREATE TABLE local_agent_profiles (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    name TEXT NOT NULL,
    description TEXT NOT NULL,
    role_prompt TEXT NOT NULL,
    model_config_id TEXT NOT NULL,
    thinking_level TEXT,
    default_plugin_ids_json TEXT NOT NULL,
    default_skill_ids_json TEXT NOT NULL,
    permission_ids_json TEXT NOT NULL DEFAULT '[]',
    heartbeat_enabled BIGINT NOT NULL DEFAULT 0 CHECK(heartbeat_enabled IN (0, 1)),
    heartbeat_interval_seconds BIGINT NOT NULL DEFAULT 900
        CHECK(heartbeat_interval_seconds BETWEEN 60 AND 86400),
    heartbeat_prompt TEXT NOT NULL DEFAULT '',
    last_heartbeat_at_unix_ms BIGINT,
    next_heartbeat_at_unix_ms BIGINT,
    avatar_data BYTEA,
    status TEXT NOT NULL CHECK(status IN ('active', 'archived')),
    created_at_unix_ms BIGINT NOT NULL,
    updated_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, id)
);

CREATE TABLE project_agent_rooms (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    project_id TEXT NOT NULL,
    name TEXT NOT NULL,
    goal TEXT NOT NULL,
    default_agent_id TEXT,
    status TEXT NOT NULL CHECK(status IN ('active', 'archived')),
    created_at_unix_ms BIGINT NOT NULL,
    updated_at_unix_ms BIGINT NOT NULL,
    conversation_kind TEXT NOT NULL DEFAULT 'project_team'
        CHECK(conversation_kind IN ('project_team', 'human_agent_direct', 'agent_agent_direct')),
    execution_paused SMALLINT NOT NULL DEFAULT 0 CHECK (execution_paused IN (0, 1)),
    direct_key TEXT,
    project_manager_agent_id TEXT,
    PRIMARY KEY(owner_user_id, id)
);

CREATE TABLE project_agent_room_members (
    owner_user_id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    agent_id TEXT NOT NULL,
    role TEXT NOT NULL,
    responsibility TEXT NOT NULL,
    plugin_allowlist_json TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('active', 'removed')),
    joined_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, room_id, agent_id)
);

CREATE TABLE project_agent_messages (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    sender_kind TEXT NOT NULL CHECK(sender_kind IN ('human', 'agent', 'system')),
    sender_id TEXT NOT NULL,
    content TEXT NOT NULL,
    reply_to_message_id TEXT,
    source_run_id TEXT,
    causation_id TEXT,
    root_message_id TEXT NOT NULL,
    hop_count BIGINT NOT NULL CHECK(hop_count >= 0),
    created_at_unix_ms BIGINT NOT NULL,
    project_selection_json TEXT,
    voice_call_id TEXT,
    voice_task_reference TEXT,
    PRIMARY KEY(owner_user_id, id),
    insertion_order BIGINT GENERATED ALWAYS AS IDENTITY
);

CREATE TABLE local_agent_direct_memory_queue (
    sequence BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    owner_user_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    UNIQUE(owner_user_id, message_id)
);

CREATE TABLE project_agent_message_mentions (
    owner_user_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    agent_id TEXT NOT NULL,
    position BIGINT NOT NULL CHECK(position >= 0),
    PRIMARY KEY(owner_user_id, message_id, agent_id)
);

CREATE TABLE project_agent_message_attachments (
    owner_user_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    id TEXT NOT NULL,
    position BIGINT NOT NULL CHECK(position >= 0),
    name TEXT NOT NULL,
    mime_type TEXT NOT NULL,
    size_bytes BIGINT NOT NULL CHECK(size_bytes > 0),
    kind TEXT NOT NULL CHECK(kind IN ('image', 'file', 'audio')),
    origin TEXT NOT NULL CHECK(origin IN ('file', 'pastedImage', 'pastedDocument', 'pastedText')),
    relative_path TEXT NOT NULL,
    sha256 TEXT,
    sync_status TEXT NOT NULL DEFAULT 'local_only'
        CHECK(sync_status IN ('local_only', 'queued', 'uploading', 'synced', 'failed')),
    artifact_id TEXT,
    storage_provider TEXT,
    bucket TEXT,
    object_key TEXT,
    remote_view_path TEXT,
    upload_error TEXT,
    synced_at_unix_ms BIGINT,
    upload_attempt BIGINT NOT NULL DEFAULT 0 CHECK(upload_attempt >= 0),
    next_retry_at_unix_ms BIGINT NOT NULL DEFAULT 0 CHECK(next_retry_at_unix_ms >= 0),
    PRIMARY KEY(owner_user_id, id),
    UNIQUE(owner_user_id, message_id, position)
);

CREATE TABLE project_agent_read_cursors (
    owner_user_id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    agent_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    message_created_at_unix_ms BIGINT NOT NULL,
    updated_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, room_id, agent_id)
);

CREATE TABLE local_agent_todos (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    agent_id TEXT NOT NULL,
    team_room_id TEXT NOT NULL,
    source_room_id TEXT,
    source_message_id TEXT,
    request_key TEXT NOT NULL,
    title TEXT NOT NULL,
    detail TEXT NOT NULL,
    priority BIGINT NOT NULL CHECK(priority BETWEEN 0 AND 100),
    sort_order BIGINT NOT NULL CHECK(sort_order >= 0),
    status TEXT NOT NULL CHECK(status IN (
        'pending', 'in_progress', 'blocked', 'completed', 'cancelled'
    )),
    blocked_reason TEXT NOT NULL,
    result TEXT NOT NULL,
    created_at_unix_ms BIGINT NOT NULL,
    updated_at_unix_ms BIGINT NOT NULL,
    execution_plan_json TEXT NOT NULL,
    execution_contract_json TEXT NOT NULL DEFAULT '{}',
    PRIMARY KEY(owner_user_id, id),
    UNIQUE(owner_user_id, agent_id, request_key)
);

CREATE TABLE local_agent_todo_sources (
    owner_user_id TEXT NOT NULL,
    todo_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    relation TEXT NOT NULL CHECK(relation IN (
        'created', 'updated', 'reprioritized', 'blocked_context'
    )),
    created_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, todo_id, conversation_id, message_id, relation)
);

CREATE TABLE local_agent_todo_events (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    todo_id TEXT NOT NULL,
    sequence BIGINT NOT NULL CHECK(sequence > 0),
    run_id TEXT,
    kind TEXT NOT NULL CHECK(kind IN (
        'started', 'progress', 'blocked', 'completed', 'cancelled'
    )),
    stage TEXT NOT NULL,
    detail TEXT NOT NULL,
    asset_update_suggestions_json TEXT NOT NULL DEFAULT '[]',
    created_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, id),
    UNIQUE(owner_user_id, todo_id, sequence)
);

CREATE TABLE local_agent_todo_event_recipients (
    owner_user_id TEXT NOT NULL,
    event_key TEXT NOT NULL,
    todo_id TEXT NOT NULL,
    event_kind TEXT NOT NULL CHECK(event_kind IN (
        'ready', 'blocked', 'completed', 'cancelled'
    )),
    recipient_agent_id TEXT NOT NULL,
    delivery_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    created_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, event_key, recipient_agent_id),
    UNIQUE(owner_user_id, delivery_id),
    insertion_order BIGINT GENERATED ALWAYS AS IDENTITY
);

CREATE TABLE local_agent_todo_dependencies (
    owner_user_id TEXT NOT NULL,
    todo_id TEXT NOT NULL,
    prerequisite_todo_id TEXT NOT NULL,
    created_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, todo_id, prerequisite_todo_id),
    CHECK(todo_id != prerequisite_todo_id)
);

CREATE TABLE local_agent_creation_proposals (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    proposer_agent_id TEXT NOT NULL,
    source_delivery_id TEXT NOT NULL,
    request_key TEXT NOT NULL,
    draft_json TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('pending', 'approved', 'rejected')),
    created_agent_id TEXT,
    created_at_unix_ms BIGINT NOT NULL,
    resolved_at_unix_ms BIGINT,
    PRIMARY KEY(owner_user_id, id),
    UNIQUE(owner_user_id, room_id, proposer_agent_id, source_delivery_id, request_key)
);

CREATE TABLE local_agent_removal_proposals (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    proposer_agent_id TEXT NOT NULL,
    source_delivery_id TEXT NOT NULL,
    request_key TEXT NOT NULL,
    draft_json TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('pending', 'approved', 'rejected')),
    created_at_unix_ms BIGINT NOT NULL,
    resolved_at_unix_ms BIGINT,
    PRIMARY KEY(owner_user_id, id),
    UNIQUE(owner_user_id, room_id, proposer_agent_id, source_delivery_id, request_key)
);

CREATE TABLE local_agent_membership_proposals (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    source_room_id TEXT NOT NULL,
    proposer_agent_id TEXT NOT NULL,
    source_delivery_id TEXT NOT NULL,
    request_key TEXT NOT NULL,
    draft_json TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('pending', 'approved', 'rejected')),
    created_at_unix_ms BIGINT NOT NULL,
    resolved_at_unix_ms BIGINT,
    PRIMARY KEY(owner_user_id, id),
    UNIQUE(
        owner_user_id, source_room_id, proposer_agent_id,
        source_delivery_id, request_key
    )
);

CREATE TABLE local_agent_team_creation_proposals (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    source_room_id TEXT NOT NULL,
    proposer_agent_id TEXT NOT NULL,
    source_delivery_id TEXT NOT NULL,
    request_key TEXT NOT NULL,
    draft_json TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('pending', 'approved', 'rejected')),
    created_room_id TEXT,
    created_at_unix_ms BIGINT NOT NULL,
    resolved_at_unix_ms BIGINT,
    PRIMARY KEY(owner_user_id, id),
    UNIQUE(owner_user_id, source_room_id, proposer_agent_id, source_delivery_id, request_key)
);

CREATE TABLE local_project_creation_proposals (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    proposer_agent_id TEXT NOT NULL,
    source_delivery_id TEXT NOT NULL,
    request_key TEXT NOT NULL,
    draft_json TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('pending', 'approved', 'rejected')),
    created_project_id TEXT,
    created_at_unix_ms BIGINT NOT NULL,
    resolved_at_unix_ms BIGINT,
    PRIMARY KEY(owner_user_id, id),
    UNIQUE(owner_user_id, room_id, proposer_agent_id, source_delivery_id, request_key)
);

CREATE TABLE local_agent_team_assets (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    team_room_id TEXT NOT NULL,
    category TEXT NOT NULL CHECK(category IN (
        'overview', 'current_progress', 'tech_stack', 'architecture',
        'conventions', 'decision', 'reference'
    )),
    title TEXT NOT NULL,
    markdown TEXT NOT NULL,
    revision BIGINT NOT NULL CHECK(revision > 0),
    status TEXT NOT NULL CHECK(status IN ('active', 'archived')),
    created_by_agent_id TEXT,
    updated_by_agent_id TEXT,
    created_at_unix_ms BIGINT NOT NULL,
    updated_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, id)
);

CREATE TABLE local_agent_team_asset_revisions (
    owner_user_id TEXT NOT NULL,
    asset_id TEXT NOT NULL,
    revision BIGINT NOT NULL CHECK(revision > 0),
    title TEXT NOT NULL,
    markdown TEXT NOT NULL,
    editor_agent_id TEXT,
    created_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, asset_id, revision)
);

CREATE TABLE local_agent_team_asset_reviews (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    team_room_id TEXT NOT NULL,
    todo_id TEXT NOT NULL,
    todo_event_id TEXT NOT NULL,
    suggestion_index BIGINT NOT NULL CHECK(suggestion_index >= 0),
    source_agent_id TEXT NOT NULL,
    category TEXT NOT NULL CHECK(category IN (
        'overview', 'current_progress', 'tech_stack', 'architecture',
        'conventions', 'decision', 'reference'
    )),
    title TEXT NOT NULL,
    markdown TEXT NOT NULL,
    rationale TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('pending', 'applied', 'rejected')),
    resolved_asset_id TEXT,
    resolved_asset_revision BIGINT CHECK(resolved_asset_revision > 0),
    reviewed_by_agent_id TEXT,
    review_reason TEXT NOT NULL DEFAULT '',
    created_at_unix_ms BIGINT NOT NULL,
    updated_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, id),
    UNIQUE(owner_user_id, todo_event_id, suggestion_index),
    CHECK(
        (status = 'pending' AND resolved_asset_id IS NULL
            AND resolved_asset_revision IS NULL
            AND reviewed_by_agent_id IS NULL AND review_reason = '')
        OR (status = 'applied' AND resolved_asset_id IS NOT NULL
            AND resolved_asset_revision IS NOT NULL
            AND reviewed_by_agent_id IS NOT NULL)
        OR (status = 'rejected' AND resolved_asset_id IS NULL
            AND resolved_asset_revision IS NULL
            AND reviewed_by_agent_id IS NOT NULL AND length(review_reason) > 0)
    )
);

CREATE TABLE local_agent_todo_attempt_history (
    owner_user_id TEXT NOT NULL,
    todo_id TEXT NOT NULL,
    delivery_id TEXT NOT NULL,
    todo_json TEXT NOT NULL,
    snapshots_json TEXT NOT NULL,
    archived_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, todo_id, delivery_id)
);

CREATE TABLE local_agent_todo_asset_snapshots (
    owner_user_id TEXT NOT NULL,
    todo_id TEXT NOT NULL,
    asset_id TEXT NOT NULL,
    team_room_id TEXT NOT NULL,
    category TEXT NOT NULL,
    title TEXT NOT NULL,
    markdown TEXT NOT NULL,
    revision BIGINT NOT NULL CHECK(revision > 0),
    captured_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, todo_id, asset_id)
);

CREATE TABLE local_project_delivery_reviews (
    owner_user_id TEXT NOT NULL,
    project_id TEXT NOT NULL,
    item_id TEXT NOT NULL,
    sequence BIGINT NOT NULL CHECK(sequence > 0),
    basis TEXT NOT NULL,
    approved BIGINT NOT NULL CHECK(approved IN (0, 1)),
    note TEXT NOT NULL,
    created_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, project_id, item_id, sequence)
);

CREATE TABLE local_agent_project_dashboards (
    owner_user_id TEXT NOT NULL,
    team_room_id TEXT NOT NULL,
    dashboard_json TEXT NOT NULL,
    revision BIGINT NOT NULL CHECK(revision > 0),
    updated_by_agent_id TEXT NOT NULL,
    updated_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, team_room_id)
);

CREATE TABLE local_agent_group_chat_runs (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    delivery_id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    project_id TEXT NOT NULL,
    agent_id TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN (
        'ready', 'running', 'paused', 'completed', 'failed', 'needsReview', 'limitReached'
    )),
    run_json TEXT NOT NULL,
    created_at_unix_ms BIGINT NOT NULL,
    updated_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, id),
    UNIQUE(owner_user_id, delivery_id)
);

CREATE TABLE "project_agent_deliveries" (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    root_message_id TEXT NOT NULL,
    target_agent_id TEXT NOT NULL,
    trigger_kind TEXT NOT NULL CHECK(trigger_kind IN ('mention', 'default_agent', 'agent_mention', 'heartbeat', 'todo', 'todo_status', 'direct_task_result')),
    status TEXT NOT NULL CHECK(status IN (
        'pending', 'running', 'completed', 'failed', 'cancelled'
    )),
    attempt BIGINT NOT NULL CHECK(attempt >= 0),
    hop_count BIGINT NOT NULL CHECK(hop_count >= 0),
    deduplication_key TEXT NOT NULL,
    response_message_id TEXT,
    last_error TEXT,
    claimed_at_unix_ms BIGINT,
    completed_at_unix_ms BIGINT,
    created_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, id),
    UNIQUE(owner_user_id, deduplication_key),
    insertion_order BIGINT GENERATED ALWAYS AS IDENTITY
);

CREATE TABLE local_agent_communication_metrics (
    owner_user_id TEXT NOT NULL,
    metric_name TEXT NOT NULL,
    dimension TEXT NOT NULL,
    event_count BIGINT NOT NULL CHECK(event_count > 0),
    total_value BIGINT NOT NULL CHECK(total_value >= 0),
    maximum_value BIGINT NOT NULL CHECK(maximum_value >= 0),
    updated_at_unix_ms BIGINT NOT NULL CHECK(updated_at_unix_ms >= 0),
    PRIMARY KEY(owner_user_id, metric_name, dimension)
);

CREATE TABLE local_agent_message_sequence_events (
    owner_user_id TEXT NOT NULL,
    run_fingerprint TEXT NOT NULL,
    sequence BIGINT NOT NULL CHECK(sequence > 0),
    character_count BIGINT NOT NULL CHECK(character_count >= 0),
    document_count BIGINT NOT NULL CHECK(document_count >= 0),
    created_at_unix_ms BIGINT NOT NULL CHECK(created_at_unix_ms >= 0),
    PRIMARY KEY(owner_user_id, run_fingerprint, sequence)
);

CREATE TABLE local_agent_direct_task_dispatches (
    owner_user_id TEXT NOT NULL,
    graph_id TEXT NOT NULL,
    request_json TEXT NOT NULL,
    published_status TEXT,
    progress_cursor BIGINT NOT NULL DEFAULT 0,
    finished BIGINT NOT NULL DEFAULT 0, published_task_version BIGINT,
    PRIMARY KEY(owner_user_id, graph_id)
);

CREATE TABLE local_agent_message_send_receipts (
    owner_user_id TEXT NOT NULL,
    send_key TEXT NOT NULL,
    signature TEXT NOT NULL,
    message_id TEXT NOT NULL,
    deliveries_json TEXT NOT NULL,
    routing_stop_reason TEXT,
    PRIMARY KEY(owner_user_id, send_key)
);

CREATE UNIQUE INDEX one_active_agent_room_per_project
    ON project_agent_rooms(owner_user_id, project_id) WHERE status = 'active';

CREATE INDEX project_agent_messages_room_order
    ON project_agent_messages(owner_user_id, room_id, created_at_unix_ms, id);

CREATE INDEX local_agent_todos_queue
    ON local_agent_todos(owner_user_id, agent_id, status, priority DESC, sort_order);

CREATE INDEX local_agent_todo_event_recipients_todo
    ON local_agent_todo_event_recipients(
        owner_user_id, todo_id, created_at_unix_ms, recipient_agent_id
    );

CREATE INDEX local_agent_todo_dependencies_prerequisite
    ON local_agent_todo_dependencies(owner_user_id, prerequisite_todo_id, todo_id);

CREATE INDEX local_agent_creation_proposals_pending
    ON local_agent_creation_proposals(owner_user_id, room_id, status, created_at_unix_ms, id);

CREATE INDEX local_agent_removal_proposals_pending
    ON local_agent_removal_proposals(owner_user_id, room_id, status, created_at_unix_ms, id);

CREATE INDEX local_agent_membership_proposals_pending
    ON local_agent_membership_proposals(
        owner_user_id, source_room_id, status, created_at_unix_ms, id
    );

CREATE INDEX local_agent_team_creation_proposals_pending
    ON local_agent_team_creation_proposals(owner_user_id, source_room_id, status, created_at_unix_ms, id);

CREATE INDEX local_project_creation_proposals_pending
    ON local_project_creation_proposals(owner_user_id, room_id, status, created_at_unix_ms, id);

CREATE INDEX local_agent_team_assets_team
    ON local_agent_team_assets(
        owner_user_id, team_room_id, status, category, updated_at_unix_ms
    );

CREATE INDEX local_agent_team_asset_reviews_queue
    ON local_agent_team_asset_reviews(
        owner_user_id, team_room_id, status, created_at_unix_ms, id
    );

CREATE INDEX local_agent_team_asset_reviews_todo
    ON local_agent_team_asset_reviews(owner_user_id, todo_id);

CREATE INDEX local_delivery_review_basis
    ON local_project_delivery_reviews(owner_user_id, basis);

CREATE INDEX local_agent_group_chat_runs_status
    ON local_agent_group_chat_runs(owner_user_id, status, updated_at_unix_ms);

CREATE INDEX local_agent_group_chat_runs_agent_recency
    ON local_agent_group_chat_runs(
        owner_user_id, agent_id, updated_at_unix_ms DESC, id DESC
    );

CREATE UNIQUE INDEX one_active_direct_conversation_per_pair
ON project_agent_rooms(owner_user_id, direct_key)
WHERE status = 'active' AND direct_key IS NOT NULL;

CREATE INDEX project_agent_deliveries_agent_queue
ON project_agent_deliveries(
    owner_user_id, target_agent_id, status, created_at_unix_ms, id
);

CREATE INDEX project_agent_attachment_sync_outbox
ON project_agent_message_attachments(
    owner_user_id, sync_status, next_retry_at_unix_ms, id
);

CREATE INDEX local_agent_message_sequence_events_window
ON local_agent_message_sequence_events(
    owner_user_id, run_fingerprint, created_at_unix_ms, sequence
);

CREATE UNIQUE INDEX one_running_manager_delivery_per_agent
ON project_agent_deliveries(owner_user_id, room_id, target_agent_id)
WHERE status = 'running' AND trigger_kind != 'todo';

CREATE UNIQUE INDEX one_running_executor_delivery_per_agent
ON project_agent_deliveries(owner_user_id, room_id, target_agent_id)
WHERE status = 'running' AND trigger_kind = 'todo';

CREATE INDEX local_agent_direct_task_pending
ON local_agent_direct_task_dispatches(owner_user_id, graph_id) WHERE finished = 0;

CREATE INDEX local_team_delivery_page
ON local_agent_todos(owner_user_id, team_room_id, updated_at_unix_ms DESC, id DESC);

ALTER TABLE project_agent_rooms ADD FOREIGN KEY(owner_user_id, default_agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE project_agent_rooms ADD FOREIGN KEY(owner_user_id, project_manager_agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE project_agent_room_members ADD FOREIGN KEY(owner_user_id, room_id)
        REFERENCES project_agent_rooms(owner_user_id, id);

ALTER TABLE project_agent_room_members ADD FOREIGN KEY(owner_user_id, agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE project_agent_messages ADD FOREIGN KEY(owner_user_id, room_id)
        REFERENCES project_agent_rooms(owner_user_id, id);

ALTER TABLE project_agent_messages ADD FOREIGN KEY(owner_user_id, reply_to_message_id)
        REFERENCES project_agent_messages(owner_user_id, id);

ALTER TABLE project_agent_messages ADD FOREIGN KEY(owner_user_id, root_message_id)
        REFERENCES project_agent_messages(owner_user_id, id) DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE local_agent_direct_memory_queue ADD FOREIGN KEY(owner_user_id, message_id) REFERENCES project_agent_messages(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE project_agent_message_mentions ADD FOREIGN KEY(owner_user_id, message_id)
        REFERENCES project_agent_messages(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE project_agent_message_mentions ADD FOREIGN KEY(owner_user_id, agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE project_agent_message_attachments ADD FOREIGN KEY(owner_user_id, message_id)
        REFERENCES project_agent_messages(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE project_agent_read_cursors ADD FOREIGN KEY(owner_user_id, room_id, agent_id)
        REFERENCES project_agent_room_members(owner_user_id, room_id, agent_id);

ALTER TABLE project_agent_read_cursors ADD FOREIGN KEY(owner_user_id, message_id)
        REFERENCES project_agent_messages(owner_user_id, id);

ALTER TABLE local_agent_todos ADD FOREIGN KEY(owner_user_id, agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE local_agent_todos ADD FOREIGN KEY(owner_user_id, team_room_id)
        REFERENCES project_agent_rooms(owner_user_id, id);

ALTER TABLE local_agent_todos ADD FOREIGN KEY(owner_user_id, source_room_id)
        REFERENCES project_agent_rooms(owner_user_id, id);

ALTER TABLE local_agent_todos ADD FOREIGN KEY(owner_user_id, source_message_id)
        REFERENCES project_agent_messages(owner_user_id, id);

ALTER TABLE local_agent_todo_sources ADD FOREIGN KEY(owner_user_id, todo_id)
        REFERENCES local_agent_todos(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE local_agent_todo_sources ADD FOREIGN KEY(owner_user_id, conversation_id)
        REFERENCES project_agent_rooms(owner_user_id, id);

ALTER TABLE local_agent_todo_sources ADD FOREIGN KEY(owner_user_id, message_id)
        REFERENCES project_agent_messages(owner_user_id, id);

ALTER TABLE local_agent_todo_events ADD FOREIGN KEY(owner_user_id, todo_id)
        REFERENCES local_agent_todos(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE local_agent_todo_event_recipients ADD FOREIGN KEY(owner_user_id, todo_id)
        REFERENCES local_agent_todos(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE local_agent_todo_event_recipients ADD FOREIGN KEY(owner_user_id, recipient_agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE local_agent_todo_event_recipients ADD FOREIGN KEY(owner_user_id, delivery_id)
        REFERENCES project_agent_deliveries(owner_user_id, id);

ALTER TABLE local_agent_todo_event_recipients ADD FOREIGN KEY(owner_user_id, message_id)
        REFERENCES project_agent_messages(owner_user_id, id);

ALTER TABLE local_agent_todo_dependencies ADD FOREIGN KEY(owner_user_id, todo_id)
        REFERENCES local_agent_todos(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE local_agent_todo_dependencies ADD FOREIGN KEY(owner_user_id, prerequisite_todo_id)
        REFERENCES local_agent_todos(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE local_agent_creation_proposals ADD FOREIGN KEY(owner_user_id, room_id, proposer_agent_id)
        REFERENCES project_agent_room_members(owner_user_id, room_id, agent_id);

ALTER TABLE local_agent_creation_proposals ADD FOREIGN KEY(owner_user_id, source_delivery_id)
        REFERENCES project_agent_deliveries(owner_user_id, id);

ALTER TABLE local_agent_creation_proposals ADD FOREIGN KEY(owner_user_id, created_agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE local_agent_removal_proposals ADD FOREIGN KEY(owner_user_id, room_id, proposer_agent_id)
        REFERENCES project_agent_room_members(owner_user_id, room_id, agent_id);

ALTER TABLE local_agent_removal_proposals ADD FOREIGN KEY(owner_user_id, source_delivery_id)
        REFERENCES project_agent_deliveries(owner_user_id, id);

ALTER TABLE local_agent_membership_proposals ADD FOREIGN KEY(owner_user_id, source_room_id, proposer_agent_id)
        REFERENCES project_agent_room_members(owner_user_id, room_id, agent_id);

ALTER TABLE local_agent_membership_proposals ADD FOREIGN KEY(owner_user_id, source_delivery_id)
        REFERENCES project_agent_deliveries(owner_user_id, id);

ALTER TABLE local_agent_team_creation_proposals ADD FOREIGN KEY(owner_user_id, source_room_id, proposer_agent_id)
        REFERENCES project_agent_room_members(owner_user_id, room_id, agent_id);

ALTER TABLE local_agent_team_creation_proposals ADD FOREIGN KEY(owner_user_id, source_delivery_id)
        REFERENCES project_agent_deliveries(owner_user_id, id);

ALTER TABLE local_agent_team_creation_proposals ADD FOREIGN KEY(owner_user_id, created_room_id)
        REFERENCES project_agent_rooms(owner_user_id, id);

ALTER TABLE local_project_creation_proposals ADD FOREIGN KEY(owner_user_id, room_id, proposer_agent_id)
        REFERENCES project_agent_room_members(owner_user_id, room_id, agent_id);

ALTER TABLE local_project_creation_proposals ADD FOREIGN KEY(owner_user_id, source_delivery_id)
        REFERENCES project_agent_deliveries(owner_user_id, id);

ALTER TABLE local_agent_team_assets ADD FOREIGN KEY(owner_user_id, team_room_id)
        REFERENCES project_agent_rooms(owner_user_id, id);

ALTER TABLE local_agent_team_assets ADD FOREIGN KEY(owner_user_id, created_by_agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE local_agent_team_assets ADD FOREIGN KEY(owner_user_id, updated_by_agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE local_agent_team_asset_revisions ADD FOREIGN KEY(owner_user_id, asset_id)
        REFERENCES local_agent_team_assets(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE local_agent_team_asset_revisions ADD FOREIGN KEY(owner_user_id, editor_agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE local_agent_team_asset_reviews ADD FOREIGN KEY(owner_user_id, team_room_id)
        REFERENCES project_agent_rooms(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE local_agent_team_asset_reviews ADD FOREIGN KEY(owner_user_id, todo_id)
        REFERENCES local_agent_todos(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE local_agent_team_asset_reviews ADD FOREIGN KEY(owner_user_id, todo_event_id)
        REFERENCES local_agent_todo_events(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE local_agent_team_asset_reviews ADD FOREIGN KEY(owner_user_id, source_agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE local_agent_team_asset_reviews ADD FOREIGN KEY(owner_user_id, resolved_asset_id)
        REFERENCES local_agent_team_assets(owner_user_id, id);

ALTER TABLE local_agent_team_asset_reviews ADD FOREIGN KEY(owner_user_id, reviewed_by_agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE local_agent_todo_asset_snapshots ADD FOREIGN KEY(owner_user_id, todo_id)
        REFERENCES local_agent_todos(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE local_agent_todo_asset_snapshots ADD FOREIGN KEY(owner_user_id, asset_id)
        REFERENCES local_agent_team_assets(owner_user_id, id);

ALTER TABLE local_agent_project_dashboards ADD FOREIGN KEY(owner_user_id, team_room_id)
        REFERENCES project_agent_rooms(owner_user_id, id) ON DELETE CASCADE;

ALTER TABLE local_agent_project_dashboards ADD FOREIGN KEY(owner_user_id, updated_by_agent_id)
        REFERENCES local_agent_profiles(owner_user_id, id);

ALTER TABLE local_agent_group_chat_runs ADD FOREIGN KEY(owner_user_id, delivery_id)
        REFERENCES project_agent_deliveries(owner_user_id, id);

ALTER TABLE local_agent_group_chat_runs ADD FOREIGN KEY(owner_user_id, room_id, agent_id)
        REFERENCES project_agent_room_members(owner_user_id, room_id, agent_id);

ALTER TABLE project_agent_deliveries ADD FOREIGN KEY(owner_user_id, room_id)
        REFERENCES project_agent_rooms(owner_user_id, id);

ALTER TABLE project_agent_deliveries ADD FOREIGN KEY(owner_user_id, message_id)
        REFERENCES project_agent_messages(owner_user_id, id);

ALTER TABLE project_agent_deliveries ADD FOREIGN KEY(owner_user_id, root_message_id)
        REFERENCES project_agent_messages(owner_user_id, id);

ALTER TABLE project_agent_deliveries ADD FOREIGN KEY(owner_user_id, room_id, target_agent_id)
        REFERENCES project_agent_room_members(owner_user_id, room_id, agent_id);

ALTER TABLE project_agent_deliveries ADD FOREIGN KEY(owner_user_id, response_message_id)
        REFERENCES project_agent_messages(owner_user_id, id);

ALTER TABLE local_agent_message_send_receipts ADD FOREIGN KEY(owner_user_id, message_id)
        REFERENCES project_agent_messages(owner_user_id, id) ON DELETE CASCADE;
