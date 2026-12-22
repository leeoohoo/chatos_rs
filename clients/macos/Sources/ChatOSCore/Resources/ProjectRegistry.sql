CREATE TABLE IF NOT EXISTS local_project_records (
    owner_user_id TEXT NOT NULL, id TEXT NOT NULL, name TEXT NOT NULL,
    description TEXT NOT NULL, workspace_id TEXT NOT NULL, relative_root TEXT NOT NULL,
    revision BIGINT NOT NULL CHECK(revision > 0),
    status TEXT NOT NULL CHECK(status IN ('active', 'archived', 'removed')),
    created_at_unix_ms BIGINT NOT NULL, updated_at_unix_ms BIGINT NOT NULL,
    PRIMARY KEY(owner_user_id, id)
);
CREATE UNIQUE INDEX IF NOT EXISTS local_project_live_binding
    ON local_project_records(owner_user_id, workspace_id, relative_root)
    WHERE status <> 'removed';
