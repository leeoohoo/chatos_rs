-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- Keep the original typed value alongside its lexical representation. The
-- latter folds case and whitespace and cannot safely serve as fact identity.
ALTER TABLE engine_memory_fact_projections ADD COLUMN fact_value JSONB;

WITH payloads AS (
    SELECT tenant_id,source_id,id,'thread_summary' AS output_kind,structured_payload
      FROM engine_summaries WHERE structured_payload IS NOT NULL
    UNION ALL
    SELECT tenant_id,source_id,id,'subject_memory',structured_payload
      FROM engine_subject_memories WHERE structured_payload IS NOT NULL
), values_by_output AS (
    SELECT p.tenant_id,p.source_id,p.id,p.output_kind,item->>'fact_id' AS fact_id,item->'value' AS value
      FROM payloads p
      CROSS JOIN LATERAL jsonb_each(
          CASE WHEN jsonb_typeof(p.structured_payload)='object'
               THEN p.structured_payload ELSE '{}'::jsonb END
      ) field
      CROSS JOIN LATERAL jsonb_array_elements(
          CASE WHEN jsonb_typeof(field.value)='array' THEN field.value ELSE '[]'::jsonb END
      ) item
     WHERE field.key IN ('completed','decisions','open_items','blockers','artifacts',
                         'constraints','stable_preferences','uncertainties')
       AND jsonb_typeof(item)='object' AND item->>'fact_id' IS NOT NULL
       AND item->'value' IS NOT NULL AND item->'value'<>'null'::jsonb
)
UPDATE engine_memory_fact_projections fact SET fact_value=entry.value
  FROM values_by_output entry
 WHERE (fact.tenant_id,fact.source_id,fact.output_kind,fact.output_id,fact.fact_id)=
       (entry.tenant_id,entry.source_id,entry.output_kind,entry.id,entry.fact_id);
