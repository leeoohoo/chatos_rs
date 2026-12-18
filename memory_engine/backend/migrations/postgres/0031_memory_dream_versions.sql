-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE TABLE engine_memory_dream_scopes (
    scope_id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tenant_id                 TEXT NOT NULL,
    source_id                 TEXT NOT NULL,
    scope_kind                TEXT NOT NULL CHECK (scope_kind IN ('thread','project','agent')),
    scope_key                 TEXT NOT NULL,
    project_partition_key     TEXT NOT NULL,
    input_revision            BIGINT NOT NULL DEFAULT 1 CHECK (input_revision>0),
    published_revision        BIGINT CHECK (published_revision>0 AND published_revision<=input_revision),
    ready_at                  TIMESTAMPTZ NOT NULL DEFAULT now(),
    paused                    BOOLEAN NOT NULL DEFAULT false,
    lease_token               UUID,
    lease_expires_at          TIMESTAMPTZ,
    consecutive_failures      INTEGER NOT NULL DEFAULT 0,
    UNIQUE (tenant_id,source_id,scope_kind,scope_key,project_partition_key),
    UNIQUE (tenant_id,source_id,scope_id),
    CHECK ((lease_token IS NULL)=(lease_expires_at IS NULL)),
    CHECK (CASE scope_kind
           WHEN 'agent' THEN project_partition_key='' AND scope_key LIKE 'agent:%'
           WHEN 'project' THEN project_partition_key=scope_key AND scope_key LIKE 'project:%'
           ELSE project_partition_key='__none__' OR project_partition_key LIKE 'project:%' END)
);

CREATE INDEX engine_memory_dream_pending_idx ON engine_memory_dream_scopes (ready_at,scope_id)
WHERE NOT paused AND published_revision IS DISTINCT FROM input_revision;

CREATE TABLE engine_memory_dream_versions (
    tenant_id                 TEXT NOT NULL,
    source_id                 TEXT NOT NULL,
    scope_id                  BIGINT NOT NULL,
    input_revision            BIGINT NOT NULL CHECK (input_revision>0),
    policy_revision           TEXT NOT NULL,
    input_count               INTEGER NOT NULL CHECK (input_count>=0),
    merged_count              INTEGER NOT NULL CHECK (merged_count>=0 AND merged_count<=input_count),
    published_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id,source_id,scope_id,input_revision),
    FOREIGN KEY (tenant_id,source_id,scope_id)
        REFERENCES engine_memory_dream_scopes (tenant_id,source_id,scope_id) ON DELETE CASCADE
);

ALTER TABLE engine_memory_dream_scopes ADD CONSTRAINT engine_memory_dream_release_fk
    FOREIGN KEY (tenant_id,source_id,scope_id,published_revision)
    REFERENCES engine_memory_dream_versions (tenant_id,source_id,scope_id,input_revision);

CREATE TABLE engine_memory_dream_members (
    tenant_id                 TEXT NOT NULL,
    source_id                 TEXT NOT NULL,
    scope_id                  BIGINT NOT NULL,
    input_revision            BIGINT NOT NULL,
    fact_id                   TEXT NOT NULL,
    canonical_id              TEXT NOT NULL,
    PRIMARY KEY (tenant_id,source_id,scope_id,input_revision,fact_id),
    FOREIGN KEY (tenant_id,source_id,scope_id,input_revision)
        REFERENCES engine_memory_dream_versions (tenant_id,source_id,scope_id,input_revision)
        ON DELETE CASCADE,
    FOREIGN KEY (tenant_id,source_id,fact_id)
        REFERENCES engine_memory_fact_projections (tenant_id,source_id,fact_id) ON DELETE CASCADE
);

CREATE INDEX engine_memory_dream_member_reverse_idx
    ON engine_memory_dream_members (tenant_id,source_id,fact_id);
CREATE INDEX engine_memory_dream_member_canonical_idx
    ON engine_memory_dream_members (tenant_id,source_id,scope_id,input_revision,canonical_id);

CREATE VIEW engine_memory_dream_current_members AS
    SELECT member.tenant_id,member.source_id,member.fact_id,member.canonical_id
      FROM engine_memory_dream_members member
      JOIN engine_memory_dream_scopes scope
        ON (scope.tenant_id,scope.source_id,scope.scope_id,scope.published_revision)=
           (member.tenant_id,member.source_id,member.scope_id,member.input_revision)
     WHERE scope.published_revision=scope.input_revision;

CREATE FUNCTION engine_memory_dream_enqueue(kind TEXT, tenant TEXT, source TEXT, scope TEXT, partition TEXT)
RETURNS VOID LANGUAGE sql AS $$
    INSERT INTO engine_memory_dream_scopes(tenant_id,source_id,scope_kind,scope_key,project_partition_key)
    SELECT tenant,source,kind,scope,COALESCE(partition,'')
    WHERE CASE kind
          WHEN 'agent' THEN partition IS NULL AND scope LIKE 'agent:%'
          WHEN 'project' THEN partition=scope AND scope LIKE 'project:%'
          ELSE partition='__none__' OR partition LIKE 'project:%' END
    ON CONFLICT (tenant_id,source_id,scope_kind,scope_key,project_partition_key) DO UPDATE
    SET input_revision=engine_memory_dream_scopes.input_revision+1,
        ready_at=LEAST(engine_memory_dream_scopes.ready_at,now()),
        consecutive_failures=0;
$$;

CREATE FUNCTION engine_memory_dream_dirty_fact()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='UPDATE' AND NEW IS NOT DISTINCT FROM OLD THEN
        RETURN NULL;
    END IF;
    IF TG_OP='DELETE' OR (TG_OP='UPDATE' AND
        (OLD.tenant_id,OLD.source_id,OLD.scope_kind,OLD.scope_key,OLD.project_partition_key)
        IS DISTINCT FROM
        (NEW.tenant_id,NEW.source_id,NEW.scope_kind,NEW.scope_key,NEW.project_partition_key)) THEN
        PERFORM engine_memory_dream_enqueue(
            OLD.scope_kind,OLD.tenant_id,OLD.source_id,OLD.scope_key,OLD.project_partition_key);
    END IF;
    IF TG_OP<>'DELETE' THEN
        PERFORM engine_memory_dream_enqueue(
            NEW.scope_kind,NEW.tenant_id,NEW.source_id,NEW.scope_key,NEW.project_partition_key);
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER engine_memory_dream_on_fact_change
AFTER INSERT OR UPDATE OR DELETE ON engine_memory_fact_projections
FOR EACH ROW EXECUTE FUNCTION engine_memory_dream_dirty_fact();

SELECT engine_memory_dream_enqueue(scope_kind,tenant_id,source_id,scope_key,project_partition_key)
FROM (
    SELECT DISTINCT scope_kind,tenant_id,source_id,scope_key,project_partition_key
    FROM engine_memory_fact_projections
    WHERE status IN ('active','uncertain')
) existing;
