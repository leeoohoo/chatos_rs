-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE FUNCTION engine_memory_recall_annotation(tenant TEXT, source TEXT, fact TEXT)
RETURNS TABLE(equivalent_ids TEXT[],conflicted BOOLEAN)
LANGUAGE sql STABLE AS $$
    SELECT COALESCE(array_agg(DISTINCT CASE WHEN r.left_fact_id=fact THEN r.right_fact_id ELSE r.left_fact_id END)
                    FILTER (WHERE r.relation='equivalent'),ARRAY[]::text[]),
           COALESCE(bool_or(r.relation='conflict'),false)
      FROM engine_memory_recall_relations r
     WHERE r.tenant_id=tenant AND r.source_id=source
       AND (r.left_fact_id=fact OR r.right_fact_id=fact)
       AND r.relation IN ('equivalent','conflict');
$$;
