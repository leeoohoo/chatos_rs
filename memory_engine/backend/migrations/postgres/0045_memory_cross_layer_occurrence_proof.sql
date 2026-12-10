-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- A project fact can cite a whole summary that contains several observations
-- of the same property. Without a time that disambiguates the source, a model
-- decision cannot choose one occurrence or join them through the derivative.
CREATE FUNCTION engine_memory_source_occurrence_unique(
    tenant TEXT, source TEXT, source_fact TEXT, derived_at TIMESTAMPTZ
) RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT 1 FROM engine_memory_eligible_facts original
         WHERE (original.tenant_id,original.source_id,original.fact_id)=($1,$2,$3)
           AND original.output_kind='thread_summary' AND original.status='active'
           AND ($4 IS NULL OR original.observed_at IS NULL OR original.observed_at=$4)
           AND NOT EXISTS (
               SELECT 1 FROM engine_memory_eligible_facts peer
                WHERE (peer.tenant_id,peer.source_id,peer.output_kind,peer.output_id)=
                      ($1,$2,original.output_kind,original.output_id)
                  AND peer.status='active' AND peer.fact_id<>original.fact_id
                  AND (peer.fact_key=original.fact_key
                       OR (peer.fact_value=original.fact_value AND
                           split_part(peer.searchable_text,' ',1)=split_part(original.searchable_text,' ',1)))
                  AND ($4 IS NULL OR peer.observed_at IS NULL OR peer.observed_at=$4)
                  AND (jsonb_array_length(peer.source_refs)=0 OR NOT (
                        peer.source_refs @> original.source_refs AND original.source_refs @> peer.source_refs
                        AND peer.observed_at IS NOT DISTINCT FROM original.observed_at
                  ))
           )
    );
$$;

CREATE OR REPLACE VIEW engine_memory_recall_relations AS
    SELECT r.*
      FROM engine_memory_dream_effective_decisions r
      JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id)
      JOIN engine_memory_eligible_facts a ON (a.tenant_id,a.source_id,a.fact_id)=
                                              (r.tenant_id,r.source_id,r.left_fact_id)
      JOIN engine_memory_eligible_facts b ON (b.tenant_id,b.source_id,b.fact_id)=
                                              (r.tenant_id,r.source_id,r.right_fact_id)
     WHERE a.status='active' AND b.status='active' AND s.published_revision IS NOT NULL
       AND r.relation IN ('equivalent','state_change','conflict')
       AND (
           r.basis='operator' OR r.relation<>'equivalent' OR a.scope_kind=b.scope_kind
           OR CASE WHEN a.scope_kind='thread'
                   THEN engine_memory_source_occurrence_unique(r.tenant_id,r.source_id,a.fact_id,b.observed_at)
                   ELSE engine_memory_source_occurrence_unique(r.tenant_id,r.source_id,b.fact_id,a.observed_at)
              END
       )
       AND NOT EXISTS (
           SELECT 1 FROM engine_memory_user_fact_controls control
            WHERE (control.tenant_id,control.source_id)=(r.tenant_id,r.source_id)
              AND control.fact_id IN (r.left_fact_id,r.right_fact_id)
              AND (control.forgotten OR control.corrected_value IS NOT NULL)
       )
       AND (
           a.scope_kind=b.scope_kind
           OR EXISTS (
               SELECT 1 FROM engine_memory_derivation_edges e
                WHERE e.tenant_id=r.tenant_id AND e.source_id=r.source_id
                  AND e.status='active' AND e.derivation_kind='project_memory'
                  AND ((e.output_id=a.output_id AND e.input_id=b.output_id)
                    OR (e.output_id=b.output_id AND e.input_id=a.output_id))
           )
       );

-- Share the resolved controls with the online readers so eligibility and
-- ranking can use a single scoped lookup.
CREATE OR REPLACE VIEW engine_memory_dream_recall_facts AS
    SELECT f.*,c.corrected_value,COALESCE(c.pinned,false) AS user_pinned,
           COALESCE(c.deprioritized,false) AS user_deprioritized,c.changed_at AS user_changed_at
      FROM engine_memory_eligible_facts f
      LEFT JOIN engine_memory_user_fact_controls c USING (tenant_id,source_id,fact_id)
     WHERE (f.status IN ('active','uncertain') OR (f.status='superseded' AND c.corrected_value IS NOT NULL))
       AND NOT COALESCE(c.forgotten,false)
       AND (c.corrected_value IS NOT NULL OR NOT engine_memory_fact_has_successor(f.tenant_id,f.source_id,f.fact_id));
