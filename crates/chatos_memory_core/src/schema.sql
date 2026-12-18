-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE TABLE IF NOT EXISTS mem_accounts(
    ns TEXT PRIMARY KEY, epoch INTEGER NOT NULL DEFAULT 0,
    pull_cursor INTEGER NOT NULL DEFAULT 0, push_cursor INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS mem_scopes(
    ns TEXT NOT NULL, scope TEXT NOT NULL, thread TEXT NOT NULL,
    agent TEXT NOT NULL, project TEXT NOT NULL,
    PRIMARY KEY(ns,scope), UNIQUE(ns,thread,project)
);
CREATE TABLE IF NOT EXISTS mem_records(
    rowid INTEGER PRIMARY KEY,
    ns TEXT NOT NULL, scope TEXT NOT NULL, id TEXT NOT NULL,
    conversation TEXT NOT NULL, turn TEXT NOT NULL, unit TEXT NOT NULL,
    at_us INTEGER NOT NULL, body TEXT NOT NULL, payload TEXT NOT NULL,
    digest TEXT NOT NULL, local_origin INTEGER NOT NULL,
    UNIQUE(ns,scope,id)
);
CREATE INDEX IF NOT EXISTS mem_by_time ON mem_records(ns,scope,at_us DESC,id DESC);
CREATE INDEX IF NOT EXISTS mem_by_unit ON mem_records(ns,scope,unit,at_us,id);
CREATE INDEX IF NOT EXISTS mem_by_conversation ON mem_records(ns,conversation,scope,at_us);
CREATE VIRTUAL TABLE IF NOT EXISTS mem_search USING fts5(body,tokenize='trigram');
CREATE TRIGGER IF NOT EXISTS mem_index_insert AFTER INSERT ON mem_records BEGIN
    INSERT INTO mem_search(rowid,body) VALUES(NEW.rowid,NEW.body);
END;
CREATE TRIGGER IF NOT EXISTS mem_index_remove AFTER DELETE ON mem_records BEGIN
    DELETE FROM mem_search WHERE rowid=OLD.rowid;
END;
-- A tombstone identifies the entire atomic turn, even when it arrives before its records.
CREATE TABLE IF NOT EXISTS mem_forgotten(
    ns TEXT NOT NULL, scope TEXT NOT NULL, unit TEXT NOT NULL,
    PRIMARY KEY(ns,scope,unit)
);
CREATE TABLE IF NOT EXISTS mem_jobs(
    ns TEXT NOT NULL, scope TEXT NOT NULL, due_ms INTEGER NOT NULL,
    lease TEXT, until_ms INTEGER, leased_units TEXT, requested INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(ns,scope)
);
CREATE TABLE IF NOT EXISTS mem_summaries(
    ns TEXT NOT NULL, scope TEXT NOT NULL, id TEXT NOT NULL, payload TEXT NOT NULL,
    PRIMARY KEY(ns,scope,id)
);
-- Inverted lineage also tracks encrypted summaries that arrived before their evidence.
CREATE TABLE IF NOT EXISTS mem_inputs(
    ns TEXT NOT NULL, scope TEXT NOT NULL, unit TEXT NOT NULL, summary_id TEXT NOT NULL,
    PRIMARY KEY(ns,scope,unit,summary_id)
);
CREATE INDEX IF NOT EXISTS mem_input_summary ON mem_inputs(ns,scope,summary_id);
CREATE TRIGGER IF NOT EXISTS mem_link_inputs AFTER INSERT ON mem_summaries BEGIN
    INSERT INTO mem_inputs(ns,scope,unit,summary_id)
        SELECT NEW.ns,NEW.scope,key,NEW.id FROM json_each(NEW.payload,'$.sources');
END;
CREATE TRIGGER IF NOT EXISTS mem_unlink_inputs AFTER DELETE ON mem_summaries BEGIN
    DELETE FROM mem_inputs WHERE ns=OLD.ns AND scope=OLD.scope AND summary_id=OLD.id;
END;
CREATE TABLE IF NOT EXISTS mem_coverage(
    ns TEXT NOT NULL, scope TEXT NOT NULL, unit TEXT NOT NULL, summary_id TEXT NOT NULL,
    PRIMARY KEY(ns,scope,unit)
);
CREATE INDEX IF NOT EXISTS mem_by_summary ON mem_coverage(ns,scope,summary_id);
-- Store references only. Forgotten bodies must never be replayed from a second plaintext log.
CREATE TABLE IF NOT EXISTS mem_changes(
    seq INTEGER PRIMARY KEY AUTOINCREMENT, ns TEXT NOT NULL, scope TEXT NOT NULL,
    kind TEXT NOT NULL, target TEXT NOT NULL, op TEXT NOT NULL, UNIQUE(ns,op)
);
CREATE INDEX IF NOT EXISTS mem_by_sequence ON mem_changes(ns,seq);
CREATE TABLE IF NOT EXISTS mem_seen(ns TEXT NOT NULL, op TEXT NOT NULL, PRIMARY KEY(ns,op));

-- Never reuse cursors if a server is reset or points to a different vault.
CREATE TABLE IF NOT EXISTS mem_replica(
    ns TEXT PRIMARY KEY, vault TEXT NOT NULL
);

-- Derived observations are useful only while the summary owns its evidence.
CREATE TABLE IF NOT EXISTS mem_facts(
    ns TEXT NOT NULL, scope TEXT NOT NULL, summary_id TEXT NOT NULL, fact_id TEXT NOT NULL,
    layer TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL, expires TEXT,
    PRIMARY KEY(ns,scope,summary_id,fact_id)
);
CREATE INDEX IF NOT EXISTS mem_key_facts ON mem_facts(ns,fact_id);
CREATE INDEX IF NOT EXISTS mem_project_scopes ON mem_scopes(ns,project,agent);
CREATE TRIGGER IF NOT EXISTS mem_unlink_facts AFTER DELETE ON mem_summaries BEGIN
    DELETE FROM mem_facts WHERE ns=OLD.ns AND scope=OLD.scope AND summary_id=OLD.id;
END;
CREATE TABLE IF NOT EXISTS mem_edits(
    ns TEXT NOT NULL, op TEXT NOT NULL, fact_id TEXT NOT NULL, revision INTEGER NOT NULL,
    field TEXT NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(ns,op)
);
CREATE INDEX IF NOT EXISTS mem_edit_by_field ON mem_edits(ns,fact_id,field,revision DESC,op DESC);
-- The order is independent of delivery order. Forget is a separate, permanent field.
CREATE VIEW IF NOT EXISTS mem_overrides AS
    SELECT e.* FROM mem_edits e WHERE NOT EXISTS(
        SELECT 1 FROM mem_edits later WHERE (later.ns,later.fact_id,later.field)=(e.ns,e.fact_id,e.field)
        AND (later.revision,later.op)>(e.revision,e.op));
CREATE VIEW IF NOT EXISTS mem_muted AS
    SELECT f.ns,f.scope,i.unit,f.summary_id,f.fact_id
    FROM mem_facts f JOIN mem_inputs i USING(ns,scope,summary_id) JOIN mem_overrides e USING(ns,fact_id)
    WHERE e.field='forget' OR (e.field='value' AND json_extract(e.payload,'$.action.kind')='correct');

-- Imported legacy data has no path to the job queue, model context or sync outbox.
CREATE TABLE IF NOT EXISTS mem_archive(
    ns TEXT NOT NULL, staged INTEGER NOT NULL, id TEXT NOT NULL, at_us INTEGER NOT NULL,
    payload TEXT NOT NULL, checksum BLOB NOT NULL, PRIMARY KEY(ns,staged,id)
);
CREATE INDEX IF NOT EXISTS mem_archive_time ON mem_archive(ns,staged,at_us DESC,id DESC);
CREATE TABLE IF NOT EXISTS mem_archive_progress(
    ns TEXT PRIMARY KEY, digest TEXT NOT NULL, total INTEGER NOT NULL, epoch INTEGER NOT NULL,
    last_id TEXT NOT NULL, received INTEGER NOT NULL
);
