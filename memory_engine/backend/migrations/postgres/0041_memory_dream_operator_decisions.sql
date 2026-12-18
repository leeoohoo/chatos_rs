-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

ALTER TABLE engine_reliability_operator_actions
    DROP CONSTRAINT engine_reliability_operator_actions_action_kind_check,
    DROP CONSTRAINT engine_reliability_operator_actions_object_kind_check,
    ADD CHECK (action_kind IN (
        'retire','restore_pending','rearm','resummarize',
        'dream_pause','dream_resume','dream_requeue','dream_withdraw',
        'dream_review_pair','dream_rollback_pair'
    )),
    ADD CHECK (object_kind IN (
        'record','thread_summary','subject_memory','thread_partition','rebuild_backlog',
        'reliability_queue_item','dream_scope','dream_pair'
    ));

CREATE INDEX engine_memory_dream_live_pair_idx
    ON engine_memory_dream_relations(tenant_id,source_id,scope_id,left_fact_id,right_fact_id,
                                     (basis='operator') DESC,decided_at DESC,policy_revision DESC)
    WHERE withdrawn_at IS NULL;

-- Select the decision before filtering by relation. An operator's decision to
-- keep two observations separate also takes precedence over a model merge.
CREATE VIEW engine_memory_dream_effective_decisions AS
    SELECT r.* FROM engine_memory_dream_relations r
     WHERE r.withdrawn_at IS NULL AND NOT EXISTS (
         SELECT 1 FROM engine_memory_dream_relations newer
          WHERE (newer.tenant_id,newer.source_id,newer.scope_id,newer.left_fact_id,newer.right_fact_id)=
                (r.tenant_id,r.source_id,r.scope_id,r.left_fact_id,r.right_fact_id)
            AND newer.withdrawn_at IS NULL
            AND (newer.basis='operator',newer.decided_at,newer.policy_revision)>
                (r.basis='operator',r.decided_at,r.policy_revision)
     );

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

CREATE VIEW engine_memory_dream_review_pairs AS
    SELECT r.*,a.fact_key AS left_key,a.fact_value AS left_value,a.source_refs AS left_refs,
           a.observed_at AS left_at,a.confidence AS left_confidence,a.scope_kind AS left_scope,
           b.fact_key AS right_key,b.fact_value AS right_value,b.source_refs AS right_refs,
           b.observed_at AS right_at,b.confidence AS right_confidence,b.scope_kind AS right_scope
      FROM engine_memory_dream_effective_decisions r
      JOIN engine_memory_eligible_facts a ON (a.tenant_id,a.source_id,a.fact_id)=
                                              (r.tenant_id,r.source_id,r.left_fact_id)
      JOIN engine_memory_eligible_facts b ON (b.tenant_id,b.source_id,b.fact_id)=
                                              (r.tenant_id,r.source_id,r.right_fact_id)
     WHERE a.status='active' AND b.status='active'
       AND NOT EXISTS (
           SELECT 1 FROM engine_memory_user_fact_controls control
            WHERE (control.tenant_id,control.source_id)=(r.tenant_id,r.source_id)
              AND control.fact_id IN (r.left_fact_id,r.right_fact_id)
              AND (control.forgotten OR control.corrected_value IS NOT NULL)
       );
