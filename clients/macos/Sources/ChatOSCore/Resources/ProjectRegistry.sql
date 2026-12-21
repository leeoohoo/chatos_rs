PRAGMA journal_mode = WAL;
BEGIN IMMEDIATE;
CREATE TABLE IF NOT EXISTS local_project_records (
    owner_user_id TEXT NOT NULL, id TEXT NOT NULL, name TEXT NOT NULL,
    description TEXT NOT NULL, workspace_id TEXT NOT NULL, relative_root TEXT NOT NULL,
    revision INTEGER NOT NULL CHECK(revision > 0),
    status TEXT NOT NULL CHECK(status IN ('active', 'archived', 'removed')),
    created_at_unix_ms INTEGER NOT NULL, updated_at_unix_ms INTEGER NOT NULL,
    PRIMARY KEY(owner_user_id, id)
);
CREATE TABLE IF NOT EXISTS local_project_schema_migrations (version INTEGER PRIMARY KEY NOT NULL);
INSERT OR IGNORE INTO local_project_schema_migrations(version) VALUES (1);

-- Legacy duplicates remain readable and removable. Reject new collisions
-- inside the writing statement, including concurrent and rebind operations.
CREATE INDEX IF NOT EXISTS local_project_live_binding
    ON local_project_records(owner_user_id, workspace_id, relative_root)
    WHERE status <> 'removed';

CREATE TRIGGER IF NOT EXISTS local_project_binding_insert
BEFORE INSERT ON local_project_records
WHEN NEW.status <> 'removed' AND EXISTS (
    SELECT 1 FROM local_project_records
    WHERE owner_user_id = NEW.owner_user_id AND workspace_id = NEW.workspace_id
      AND relative_root = NEW.relative_root AND status <> 'removed'
)
BEGIN
    SELECT RAISE(ABORT, 'duplicate_project_binding');
END;

CREATE TRIGGER IF NOT EXISTS local_project_binding_update
BEFORE UPDATE OF owner_user_id, workspace_id, relative_root, status ON local_project_records
WHEN NEW.status <> 'removed' AND (
    OLD.status = 'removed' OR OLD.owner_user_id <> NEW.owner_user_id
    OR OLD.workspace_id <> NEW.workspace_id OR OLD.relative_root <> NEW.relative_root
) AND EXISTS (
    SELECT 1 FROM local_project_records
    WHERE owner_user_id = NEW.owner_user_id AND workspace_id = NEW.workspace_id
      AND relative_root = NEW.relative_root AND status <> 'removed' AND rowid <> OLD.rowid
)
BEGIN
    SELECT RAISE(ABORT, 'duplicate_project_binding');
END;
INSERT OR IGNORE INTO local_project_schema_migrations(version) VALUES (3);
COMMIT;
