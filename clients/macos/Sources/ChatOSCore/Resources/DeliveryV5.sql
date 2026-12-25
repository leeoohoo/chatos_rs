CREATE TABLE IF NOT EXISTS local_direct_change_intents (
    owner_user_id TEXT NOT NULL, room_id TEXT NOT NULL, operation_id TEXT NOT NULL,
    graph_id TEXT NOT NULL, command_json TEXT NOT NULL,
    phase TEXT NOT NULL CHECK(phase IN ('prepared','confirmed','rejected')),
    created_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, operation_id)
);
CREATE UNIQUE INDEX IF NOT EXISTS local_direct_change_open ON local_direct_change_intents(owner_user_id,room_id)
    WHERE phase='prepared';
CREATE INDEX IF NOT EXISTS local_direct_activity_lookup ON local_agent_direct_task_dispatches
    (owner_user_id, (request_json::json #>> '{source,agentID}'), finished,graph_id);
CREATE TABLE IF NOT EXISTS local_delivery_operations (
    owner_user_id TEXT NOT NULL, operation_id TEXT NOT NULL,
    project_id TEXT NOT NULL, item_id TEXT NOT NULL, sequence BIGINT NOT NULL,
    fingerprint TEXT NOT NULL, successor_id TEXT, held_version TEXT,
    PRIMARY KEY(owner_user_id, operation_id),
    UNIQUE(owner_user_id, project_id, item_id, sequence)
);
CREATE TABLE IF NOT EXISTS local_delivery_roles (
    owner_user_id TEXT NOT NULL, room_id TEXT NOT NULL, agent_id TEXT NOT NULL,
    role_name TEXT NOT NULL, request_key TEXT NOT NULL,
    PRIMARY KEY(owner_user_id, room_id, role_name),
    UNIQUE(owner_user_id,request_key,role_name)
);
CREATE TABLE IF NOT EXISTS local_agent_visibility (
    owner_user_id TEXT NOT NULL, agent_id TEXT NOT NULL, pinned BIGINT NOT NULL DEFAULT 0,
    PRIMARY KEY(owner_user_id,agent_id)
);
CREATE TABLE IF NOT EXISTS local_delivery_links (
    owner_user_id TEXT NOT NULL, project_id TEXT NOT NULL, operation_id TEXT NOT NULL,
    request_id TEXT NOT NULL, parent_id TEXT NOT NULL, todo_id TEXT NOT NULL,
    fingerprint TEXT NOT NULL, parent_requirement BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id,operation_id),
    UNIQUE(owner_user_id,project_id,todo_id)
);
