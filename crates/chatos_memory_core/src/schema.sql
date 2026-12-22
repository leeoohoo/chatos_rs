-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE TABLE mem_accounts(
    ns TEXT PRIMARY KEY, epoch BIGINT NOT NULL DEFAULT 0,
    pull_cursor BIGINT NOT NULL DEFAULT 0, push_cursor BIGINT NOT NULL DEFAULT 0
);
CREATE TABLE mem_scopes(
    ns TEXT NOT NULL, scope TEXT NOT NULL, thread TEXT NOT NULL,
    agent TEXT NOT NULL, project TEXT NOT NULL,
    PRIMARY KEY(ns,scope), UNIQUE(ns,thread,project)
);
CREATE TABLE mem_records(
    ns TEXT NOT NULL, scope TEXT NOT NULL, id TEXT NOT NULL,
    conversation TEXT NOT NULL, turn TEXT NOT NULL, unit TEXT NOT NULL,
    at_us BIGINT NOT NULL, body TEXT NOT NULL, payload TEXT NOT NULL,
    digest TEXT NOT NULL, local_origin BOOLEAN NOT NULL,
    UNIQUE(ns,scope,id)
);
CREATE INDEX mem_by_time ON mem_records(ns,scope,at_us DESC,id DESC);
CREATE INDEX mem_by_unit ON mem_records(ns,scope,unit,at_us,id);
CREATE INDEX mem_by_conversation ON mem_records(ns,conversation,scope,at_us);
-- A tombstone identifies the entire atomic turn, even when it arrives before its records.
CREATE TABLE mem_forgotten(
    ns TEXT NOT NULL, scope TEXT NOT NULL, unit TEXT NOT NULL,
    PRIMARY KEY(ns,scope,unit)
);
CREATE TABLE mem_jobs(
    ns TEXT NOT NULL, scope TEXT NOT NULL, due_ms BIGINT NOT NULL,
    lease TEXT, until_ms BIGINT, leased_units TEXT, requested BOOLEAN NOT NULL DEFAULT FALSE,
    PRIMARY KEY(ns,scope)
);
CREATE TABLE mem_summaries(
    ns TEXT NOT NULL, scope TEXT NOT NULL, id TEXT NOT NULL, payload TEXT NOT NULL,
    PRIMARY KEY(ns,scope,id)
);
-- Inverted lineage also tracks encrypted summaries that arrived before their evidence.
CREATE TABLE mem_inputs(
    ns TEXT NOT NULL, scope TEXT NOT NULL, unit TEXT NOT NULL, summary_id TEXT NOT NULL,
    PRIMARY KEY(ns,scope,unit,summary_id)
);
CREATE INDEX mem_input_summary ON mem_inputs(ns,scope,summary_id);
CREATE FUNCTION link_summary_inputs() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO mem_inputs(ns,scope,unit,summary_id)
        SELECT NEW.ns, NEW.scope, json_object_keys(NEW.payload::json->'sources'), NEW.id;
    RETURN NEW;
END;
$$;
CREATE TRIGGER mem_link_inputs AFTER INSERT ON mem_summaries
    FOR EACH ROW EXECUTE FUNCTION link_summary_inputs();
CREATE TABLE mem_coverage(
    ns TEXT NOT NULL, scope TEXT NOT NULL, unit TEXT NOT NULL, summary_id TEXT NOT NULL,
    PRIMARY KEY(ns,scope,unit)
);
CREATE INDEX mem_by_summary ON mem_coverage(ns,scope,summary_id);
-- Store references only. Forgotten bodies must never be replayed from a second plaintext log.
CREATE TABLE mem_changes(
    seq BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, ns TEXT NOT NULL, scope TEXT NOT NULL,
    kind TEXT NOT NULL, target TEXT NOT NULL, op TEXT NOT NULL, UNIQUE(ns,op)
);
CREATE INDEX mem_by_sequence ON mem_changes(ns,seq);
CREATE TABLE mem_seen(ns TEXT NOT NULL, op TEXT NOT NULL, PRIMARY KEY(ns,op));

-- Never reuse cursors if a server is reset or points to a different vault.
CREATE TABLE mem_replica(
    ns TEXT PRIMARY KEY, vault TEXT NOT NULL
);

-- Derived observations are useful only while the summary owns its evidence.
CREATE TABLE mem_facts(
    ns TEXT NOT NULL, scope TEXT NOT NULL, summary_id TEXT NOT NULL, fact_id TEXT NOT NULL,
    layer TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL, expires TEXT,
    PRIMARY KEY(ns,scope,summary_id,fact_id)
);
CREATE INDEX mem_key_facts ON mem_facts(ns,fact_id);
CREATE INDEX mem_project_scopes ON mem_scopes(ns,project,agent);
CREATE FUNCTION unlink_summary() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM mem_inputs WHERE ns=OLD.ns AND scope=OLD.scope AND summary_id=OLD.id;
    DELETE FROM mem_facts WHERE ns=OLD.ns AND scope=OLD.scope AND summary_id=OLD.id;
    RETURN OLD;
END;
$$;
CREATE TRIGGER mem_unlink AFTER DELETE ON mem_summaries
    FOR EACH ROW EXECUTE FUNCTION unlink_summary();

CREATE TABLE mem_edits(
    ns TEXT NOT NULL, op TEXT NOT NULL, fact_id TEXT NOT NULL, revision BIGINT NOT NULL,
    field TEXT NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(ns,op)
);
CREATE INDEX mem_edit_by_field ON mem_edits(ns,fact_id,field,revision DESC,op DESC);
-- The order is independent of delivery order. Forget is a separate, permanent field.
CREATE VIEW mem_overrides AS
    SELECT e.* FROM mem_edits e WHERE NOT EXISTS(
        SELECT 1 FROM mem_edits later WHERE (later.ns,later.fact_id,later.field)=(e.ns,e.fact_id,e.field)
        AND (later.revision,later.op)>(e.revision,e.op));
CREATE VIEW mem_muted AS
    SELECT f.ns,f.scope,i.unit,f.summary_id,f.fact_id
    FROM mem_facts f JOIN mem_inputs i USING(ns,scope,summary_id) JOIN mem_overrides e USING(ns,fact_id)
    WHERE e.field='forget' OR (e.field='value' AND e.payload::json #>> '{action,kind}'='correct');

-- Imported legacy data has no path to the job queue, model context or sync outbox.
CREATE TABLE mem_archive(
    ns TEXT NOT NULL, staged BIGINT NOT NULL, id TEXT NOT NULL, at_us BIGINT NOT NULL,
    payload TEXT NOT NULL, checksum BYTEA NOT NULL, PRIMARY KEY(ns,staged,id)
);
CREATE INDEX mem_archive_time ON mem_archive(ns,staged,at_us DESC,id DESC);
CREATE TABLE mem_archive_progress(
    ns TEXT PRIMARY KEY, digest TEXT NOT NULL, total BIGINT NOT NULL, epoch BIGINT NOT NULL,
    last_id TEXT NOT NULL, received BIGINT NOT NULL
);
