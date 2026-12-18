-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

ALTER TABLE engine_derived_event_outbox
    DROP CONSTRAINT engine_derived_event_outbox_event_kind_check,
    DROP CONSTRAINT engine_derived_event_outbox_aggregate_kind_check,
    ADD CHECK (event_kind IN (
        'thread_summary_requested','thread_rollup_requested','subject_memory_source_requested',
        'subject_memory_rollup_requested','derivation_rebuild_requested','memory_dream_adjudication_requested'
    )),
    ADD CHECK (aggregate_kind IN (
        'thread_partition','thread_summary','subject_memory','subject_memory_scope','dream_scope'
    ));

ALTER TABLE engine_memory_dream_versions
    ADD COLUMN adjudication_status TEXT NOT NULL DEFAULT 'pending'
        CHECK (adjudication_status IN ('pending','ready','running','done','failed')),
    ADD COLUMN adjudication_attempt INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN adjudication_token UUID,
    ADD COLUMN adjudication_after TIMESTAMPTZ NOT NULL DEFAULT now(),
    ADD CONSTRAINT engine_dream_adjudication_token_check
        CHECK ((adjudication_status='running')=(adjudication_token IS NOT NULL));

CREATE INDEX engine_memory_dream_adjudication_idx
    ON engine_memory_dream_versions(adjudication_after,scope_id)
    WHERE adjudication_status IN ('ready','running');

CREATE TABLE engine_memory_dream_judgments (
    tenant_id          TEXT NOT NULL,
    source_id          TEXT NOT NULL,
    generation_id     TEXT NOT NULL,
    scope_id           BIGINT NOT NULL,
    input_revision     BIGINT NOT NULL,
    pair_count         INTEGER NOT NULL CHECK (pair_count BETWEEN 1 AND 12),
    PRIMARY KEY (tenant_id,source_id,generation_id),
    FOREIGN KEY (tenant_id,source_id,generation_id)
        REFERENCES engine_generation_commits (tenant_id,source_id,generation_id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id,source_id,scope_id,input_revision)
        REFERENCES engine_memory_dream_versions (tenant_id,source_id,scope_id,input_revision) ON DELETE CASCADE
);

ALTER TABLE engine_memory_dream_relations ADD COLUMN generation_id TEXT;
ALTER TABLE engine_memory_dream_relations ADD FOREIGN KEY (tenant_id,source_id,generation_id)
    REFERENCES engine_memory_dream_judgments(tenant_id,source_id,generation_id) ON DELETE CASCADE;
ALTER TABLE engine_memory_dream_relations ADD CHECK ((basis='model')=(generation_id IS NOT NULL));

ALTER TABLE engine_generation_commits
    DROP CONSTRAINT engine_generation_commits_generation_kind_check,
    DROP CONSTRAINT engine_generation_commits_output_kind_check,
    ADD CHECK (generation_kind IN (
        'thread_summary','thread_rollup','project_memory','agent_memory','subject_memory_rollup','dream_adjudication'
    )),
    ADD CHECK (output_kind IS NULL OR output_kind IN ('thread_summary','subject_memory','dream_judgment')),
    ADD CHECK (output_kind IS NULL OR (generation_kind='dream_adjudication')=(output_kind='dream_judgment'));

DROP TRIGGER engine_generation_commit_validation ON engine_generation_commits;
CREATE CONSTRAINT TRIGGER engine_generation_commit_validation
AFTER INSERT OR UPDATE ON engine_generation_commits
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
WHEN (NEW.generation_kind<>'dream_adjudication')
EXECUTE FUNCTION engine_validate_generation_commit();

CREATE FUNCTION engine_validate_dream_generation_commit()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM engine_job_runs j
         WHERE j.id=NEW.job_run_id AND j.tenant_id=NEW.tenant_id
           AND j.source_id=NEW.source_id AND j.job_type='dream_adjudication'
    ) THEN
        RAISE EXCEPTION 'dream generation job scope does not match tenant/source';
    END IF;
    IF NEW.status='committed' AND NOT EXISTS (
        SELECT 1 FROM engine_memory_dream_judgments j
        JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id)
        WHERE (j.tenant_id,j.source_id,j.generation_id)=(NEW.tenant_id,NEW.source_id,NEW.generation_id)
          AND j.generation_id=NEW.output_id
          AND NEW.project_partition_key IS NOT DISTINCT FROM NULLIF(s.project_partition_key,'')
          AND NEW.config_snapshot->>'scope_id'=j.scope_id::text
          AND NEW.config_snapshot->>'input_revision'=j.input_revision::text
    ) THEN
        RAISE EXCEPTION 'dream generation must reference its scoped judgment';
    END IF;
    RETURN NEW;
END;
$$;

CREATE CONSTRAINT TRIGGER engine_dream_generation_commit_validation
AFTER INSERT OR UPDATE ON engine_generation_commits
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
WHEN (NEW.generation_kind='dream_adjudication')
EXECUTE FUNCTION engine_validate_dream_generation_commit();

-- Versioned evidence groups published before adjudication was introduced.
INSERT INTO engine_derived_event_outbox(
    tenant_id,source_id,event_id,event_kind,aggregate_kind,aggregate_id,
    project_partition_key,dispatch_version,payload)
SELECT s.tenant_id,s.source_id,'mevt_'||gen_random_uuid(),'memory_dream_adjudication_requested',
       'dream_scope',s.scope_id::text,NULLIF(s.project_partition_key,''),s.published_revision,
       jsonb_build_object('schema_version','memory_derived_event_v1')
  FROM engine_memory_dream_scopes s
 WHERE s.published_revision=s.input_revision;
