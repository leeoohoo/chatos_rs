-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

ALTER TABLE engine_memory_fact_projections
    ADD COLUMN source_fact_refs JSONB NOT NULL DEFAULT '[]'::jsonb
    CHECK (jsonb_typeof(source_fact_refs)='array');

CREATE FUNCTION engine_memory_fact_refs_digest(refs JSONB)
RETURNS BYTEA LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
    SELECT sha256(convert_to(COALESCE(jsonb_agg(ref ORDER BY ref COLLATE "C"),'[]'::jsonb)::text,'UTF8'))
      FROM jsonb_array_elements_text(refs) AS items(ref);
$$;

CREATE UNIQUE INDEX engine_memory_fact_occurrence_idx ON engine_memory_fact_projections (
    tenant_id,source_id,output_kind,output_id,fact_key,normalized_value_hash,observed_at,
    engine_memory_fact_refs_digest(source_refs),engine_memory_fact_refs_digest(source_fact_refs)
) NULLS NOT DISTINCT;

ALTER TABLE engine_memory_fact_projections
    DROP CONSTRAINT engine_memory_fact_projection_tenant_id_source_id_output_ki_key;

CREATE OR REPLACE FUNCTION engine_validate_memory_fact_supersession()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    newer engine_memory_fact_projections%ROWTYPE;
    older engine_memory_fact_projections%ROWTYPE;
BEGIN
    SELECT * INTO newer FROM engine_memory_fact_projections
      WHERE (tenant_id,source_id,fact_id)=(NEW.tenant_id,NEW.source_id,NEW.newer_fact_id) FOR UPDATE;
    SELECT * INTO older FROM engine_memory_fact_projections
      WHERE (tenant_id,source_id,fact_id)=(NEW.tenant_id,NEW.source_id,NEW.superseded_fact_id) FOR UPDATE;
    IF newer.fact_id IS NULL OR older.fact_id IS NULL THEN
        RAISE EXCEPTION 'memory fact supersession endpoint is missing';
    END IF;
    IF newer.scope_kind <> older.scope_kind OR newer.scope_key <> older.scope_key
       OR newer.project_partition_key IS DISTINCT FROM older.project_partition_key THEN
        RAISE EXCEPTION 'memory fact supersession crosses scope';
    END IF;
    IF newer.created_at < older.created_at THEN
        RAISE EXCEPTION 'older memory fact cannot supersede newer fact';
    END IF;
    IF split_part(newer.searchable_text,' ',1)='completed' AND split_part(older.searchable_text,' ',1)='completed'
       AND (newer.fact_key<>older.fact_key
            OR (newer.observed_at IS NOT NULL AND older.observed_at IS NOT NULL AND newer.observed_at<>older.observed_at)
            OR NOT (
                (newer.source_refs<>'[]'::jsonb AND newer.source_refs @> older.source_refs AND older.source_refs @> newer.source_refs
                 AND newer.source_fact_refs @> older.source_fact_refs AND older.source_fact_refs @> newer.source_fact_refs)
                OR newer.source_fact_refs=jsonb_build_array(older.fact_id)
            )) THEN
        RAISE EXCEPTION 'an independent completed occurrence cannot supersede another occurrence';
    END IF;
    IF EXISTS (
        WITH RECURSIVE reachable(fact_id) AS (
            SELECT superseded_fact_id FROM engine_memory_fact_supersessions
             WHERE (tenant_id,source_id,newer_fact_id)=(NEW.tenant_id,NEW.source_id,NEW.superseded_fact_id)
            UNION
            SELECT edge.superseded_fact_id FROM engine_memory_fact_supersessions edge
              JOIN reachable path ON edge.newer_fact_id=path.fact_id
             WHERE (edge.tenant_id,edge.source_id)=(NEW.tenant_id,NEW.source_id)
        ) SELECT 1 FROM reachable WHERE fact_id=NEW.newer_fact_id
    ) THEN
        RAISE EXCEPTION 'memory fact supersession cycle';
    END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION engine_memory_control_occurrence_hash(value JSONB, collection TEXT, observed TIMESTAMPTZ,
                                                      refs JSONB, fact_refs JSONB)
RETURNS TEXT LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT CASE WHEN collection='completed' AND value IS NOT NULL AND refs<>'[]'::jsonb THEN
        'occurrence:'||encode(sha256(convert_to(jsonb_build_array(
            value,extract(epoch FROM observed),
            encode(engine_memory_fact_refs_digest(CASE WHEN fact_refs='[]'::jsonb THEN refs ELSE fact_refs END),'hex')
        )::text,'UTF8')),'hex')
        ELSE engine_memory_control_value_hash(value) END;
$$;

CREATE OR REPLACE VIEW engine_memory_user_fact_controls AS
    SELECT f.tenant_id,f.source_id,f.fact_id,c.revision,c.corrected_value,
           c.pinned,c.deprioritized,c.forgotten,a.created_at AS changed_at,c.corrected_at
      FROM engine_memory_fact_projections f
      JOIN engine_memory_dream_scopes s ON (s.tenant_id,s.source_id,s.scope_kind,s.scope_key,s.project_partition_key)=
                                            (f.tenant_id,f.source_id,f.scope_kind,f.scope_key,COALESCE(f.project_partition_key,''))
      CROSS JOIN LATERAL (
          SELECT engine_memory_control_occurrence_hash(f.fact_value,split_part(f.searchable_text,' ',1),
                                                       f.observed_at,f.source_refs,f.source_fact_refs) AS key
      ) occurrence
      JOIN LATERAL (
          SELECT c.* FROM engine_memory_user_controls c
           WHERE (c.tenant_id,c.source_id,c.scope_id,c.fact_key)=(s.tenant_id,s.source_id,s.scope_id,f.fact_key)
             AND c.value_hash IN (occurrence.key,engine_memory_control_value_hash(f.fact_value))
           ORDER BY c.forgotten DESC,(c.value_hash=occurrence.key) DESC LIMIT 1
      ) c ON true
      JOIN engine_memory_user_actions a ON (a.tenant_id,a.source_id,a.operation_id)=
                                             (c.tenant_id,c.source_id,c.latest_operation);

CREATE OR REPLACE VIEW engine_memory_eligible_facts AS
    SELECT f.*
      FROM engine_memory_fact_projections f
     WHERE CASE WHEN engine_memory_output_withheld(f.tenant_id,f.source_id,f.output_kind,f.output_id)
                THEN engine_memory_withheld_fact_visible(f.tenant_id,f.source_id,f.fact_id,16)
                ELSE true END
       AND ((f.output_kind='thread_summary' AND EXISTS (
                SELECT 1 FROM engine_summaries s
                 WHERE (s.tenant_id,s.source_id,s.id)=(f.tenant_id,f.source_id,f.output_id)
                   AND s.status='done' AND s.recall_eligible))
        OR (f.output_kind='subject_memory' AND EXISTS (
                SELECT 1 FROM engine_subject_memories m
                 WHERE (m.tenant_id,m.source_id,m.id)=(f.tenant_id,f.source_id,f.output_id)
                   AND m.status='active' AND m.recall_eligible)));

CREATE OR REPLACE VIEW engine_memory_dream_recall_facts AS
    SELECT f.tenant_id,f.source_id,f.fact_id,f.output_kind,f.output_id,f.scope_kind,f.scope_key,
           f.project_partition_key,f.fact_key,f.normalized_value_hash,f.searchable_text,f.status,
           f.confidence,f.observed_at,f.source_refs,f.created_at,f.retired_at,f.fact_value,
           c.corrected_value,COALESCE(c.pinned,false) AS user_pinned,
           COALESCE(c.deprioritized,false) AS user_deprioritized,c.changed_at AS user_changed_at,
           expiry.expires_at,f.source_fact_refs
      FROM engine_memory_eligible_facts f
      LEFT JOIN engine_memory_user_fact_controls c USING (tenant_id,source_id,fact_id)
      LEFT JOIN engine_memory_fact_expirations expiry USING (tenant_id,source_id,fact_id)
     WHERE (f.status IN ('active','uncertain') OR (f.status='superseded' AND c.corrected_value IS NOT NULL))
       AND NOT COALESCE(c.forgotten,false)
       AND (expiry.expires_at IS NULL OR expiry.expires_at>now() OR c.pinned OR c.corrected_value IS NOT NULL)
       AND (c.corrected_value IS NOT NULL OR NOT engine_memory_fact_has_successor(f.tenant_id,f.source_id,f.fact_id));

CREATE FUNCTION engine_memory_cross_layer_occurrence_link(tenant TEXT, source TEXT, original TEXT, derived TEXT)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT 1 FROM engine_memory_eligible_facts parent
        JOIN engine_memory_eligible_facts child USING (tenant_id,source_id)
        WHERE (parent.tenant_id,parent.source_id,parent.fact_id)=($1,$2,$3)
          AND child.fact_id=$4 AND child.source_refs ? parent.output_id
          AND (parent.observed_at IS NULL OR child.observed_at IS NULL OR parent.observed_at=child.observed_at)
          AND CASE WHEN child.source_fact_refs='[]'::jsonb
                   THEN engine_memory_source_occurrence_unique($1,$2,$3,child.observed_at)
                   ELSE child.source_fact_refs=jsonb_build_array($3) END
    );
$$;

CREATE OR REPLACE VIEW engine_memory_recall_relations AS
    SELECT r.*
      FROM engine_memory_dream_effective_decisions r
      JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id)
      JOIN engine_memory_eligible_facts a ON (a.tenant_id,a.source_id,a.fact_id)=(r.tenant_id,r.source_id,r.left_fact_id)
      JOIN engine_memory_eligible_facts b ON (b.tenant_id,b.source_id,b.fact_id)=(r.tenant_id,r.source_id,r.right_fact_id)
     WHERE a.status='active' AND b.status='active' AND s.published_revision IS NOT NULL
       AND r.relation IN ('equivalent','state_change','conflict')
       AND (r.basis='operator' OR r.relation<>'equivalent'
            OR CASE WHEN a.scope_kind=b.scope_kind THEN a.source_fact_refs=b.source_fact_refs
                    WHEN a.scope_kind='thread' THEN engine_memory_cross_layer_occurrence_link(r.tenant_id,r.source_id,a.fact_id,b.fact_id)
                    ELSE engine_memory_cross_layer_occurrence_link(r.tenant_id,r.source_id,b.fact_id,a.fact_id) END)
       AND NOT EXISTS (
           SELECT 1 FROM engine_memory_user_fact_controls control
            WHERE (control.tenant_id,control.source_id)=(r.tenant_id,r.source_id)
              AND control.fact_id IN (r.left_fact_id,r.right_fact_id)
              AND (control.forgotten OR control.corrected_value IS NOT NULL)
       )
       AND (a.scope_kind=b.scope_kind OR EXISTS (
           SELECT 1 FROM engine_memory_derivation_edges e
            WHERE e.tenant_id=r.tenant_id AND e.source_id=r.source_id
              AND e.status='active' AND e.derivation_kind='project_memory'
              AND ((e.output_id=a.output_id AND e.input_id=b.output_id)
                OR (e.output_id=b.output_id AND e.input_id=a.output_id))
       ));

CREATE OR REPLACE FUNCTION engine_memory_fact_input(
    tenant TEXT, source TEXT, derived_fact TEXT, input_kind TEXT, input_id TEXT
) RETURNS TEXT LANGUAGE sql STABLE AS $$
    WITH matches AS (
    SELECT parent.output_kind,parent.fact_id,parent.source_refs,count(*) OVER () AS matching_count
      FROM engine_memory_fact_projections child
      JOIN engine_memory_fact_projections parent USING (tenant_id,source_id)
     WHERE (child.tenant_id,child.source_id,child.fact_id)=($1,$2,$3)
       AND (parent.output_kind,parent.output_id)=($4,$5)
       AND parent.status<>'retired'
       AND (
           child.source_fact_refs ? parent.fact_id
           OR (child.source_fact_refs='[]'::jsonb
               AND parent.fact_key=child.fact_key AND parent.fact_value=child.fact_value
               AND split_part(parent.searchable_text,' ',1)=split_part(child.searchable_text,' ',1)
               AND (parent.observed_at IS NULL OR child.observed_at IS NULL OR parent.observed_at=child.observed_at))
           OR EXISTS (
               SELECT 1 FROM engine_memory_dream_effective_decisions r
                 JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id)
                WHERE (r.tenant_id,r.source_id,r.left_fact_id,r.right_fact_id)=
                      ($1,$2,LEAST(parent.fact_id,child.fact_id),GREATEST(parent.fact_id,child.fact_id))
                  AND r.basis='operator' AND r.relation='equivalent' AND s.published_revision IS NOT NULL
           )
       )
    )
    SELECT parent.fact_id FROM matches parent
     WHERE parent.matching_count=1 AND jsonb_array_length(parent.source_refs)>0
       AND NOT EXISTS (
           SELECT 1 FROM jsonb_array_elements_text(parent.source_refs) ref(id)
            WHERE NOT EXISTS (
                SELECT 1 FROM engine_summary_record_coverage c
                 WHERE parent.output_kind='thread_summary'
                   AND (c.tenant_id,c.source_id,c.summary_id,c.record_id)=($1,$2,$5,ref.id)
            ) AND NOT EXISTS (
                SELECT 1 FROM engine_memory_derivation_edges e
                 WHERE (e.tenant_id,e.source_id,e.output_kind,e.output_id,e.input_id)=($1,$2,$4,$5,ref.id)
            )
       );
$$;

-- Before this migration, fact-level parent references were archived in the
-- generated payload. Import only references whose persisted derivation agrees.
WITH documents AS (
    SELECT tenant_id,source_id,'thread_summary' AS kind,id,structured_payload AS payload
      FROM engine_summaries WHERE structured_payload IS NOT NULL
    UNION ALL
    SELECT tenant_id,source_id,'subject_memory',id,structured_payload
      FROM engine_subject_memories WHERE structured_payload IS NOT NULL
), citations AS (
    SELECT d.tenant_id,d.source_id,d.kind,d.id,fact->>'fact_id' AS fact_id,fact->'source_fact_refs' AS refs
      FROM documents d CROSS JOIN LATERAL
           jsonb_path_query(d.payload,'$.*[*] ? (exists(@.source_fact_refs))') fact
), validated AS (
    SELECT child.tenant_id,child.source_id,child.fact_id,c.refs
      FROM citations c JOIN engine_memory_fact_projections child
        ON (child.tenant_id,child.source_id,child.output_kind,child.output_id,child.fact_id)=
           (c.tenant_id,c.source_id,c.kind,c.id,c.fact_id)
     WHERE jsonb_typeof(c.refs)='array' AND c.refs<>'[]'::jsonb
       AND NOT EXISTS (
           SELECT 1 FROM jsonb_array_elements_text(c.refs) ref(id) WHERE NOT EXISTS (
               SELECT 1 FROM engine_memory_fact_projections parent JOIN engine_memory_derivation_edges e
                 ON (e.tenant_id,e.source_id,e.input_kind,e.input_id)=
                    (parent.tenant_id,parent.source_id,parent.output_kind,parent.output_id)
                WHERE (parent.tenant_id,parent.source_id,parent.fact_id)=(c.tenant_id,c.source_id,ref.id)
                  AND (e.output_kind,e.output_id)=(c.kind,c.id) AND child.source_refs ? parent.output_id
           )
       )
)
UPDATE engine_memory_fact_projections child SET source_fact_refs=v.refs FROM validated v
 WHERE (child.tenant_id,child.source_id,child.fact_id)=(v.tenant_id,v.source_id,v.fact_id);

-- Revoke cached blocks that were folded before explicit occurrence references
-- and conservative whole-document fallback were applied.
INSERT INTO engine_memory_recall_epochs(tenant_id,source_id,revision)
SELECT DISTINCT tenant_id,source_id,1 FROM engine_memory_fact_projections
ON CONFLICT (tenant_id,source_id) DO UPDATE SET revision=engine_memory_recall_epochs.revision+1;
