-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- Prepare the recursive lineage lookup only for sources with withheld records.
-- The direct output fence still applies even when the source has no such records.
CREATE OR REPLACE FUNCTION engine_memory_output_withheld(tenant TEXT, source TEXT, kind TEXT, id TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM engine_memory_withheld_outputs w
         WHERE (w.tenant_id,w.source_id,w.output_kind,w.output_id)=($1,$2,$3,$4)
    ) THEN
        RETURN true;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM engine_memory_withheld_records w
         WHERE (w.tenant_id,w.source_id)=($1,$2)
    ) THEN
        RETURN false;
    END IF;
    RETURN EXISTS (
        WITH RECURSIVE ancestors(output_kind,output_id) AS (
            SELECT $3,$4
            UNION
            SELECT e.input_kind,e.input_id
              FROM engine_memory_derivation_edges e JOIN ancestors a
                ON (e.output_kind,e.output_id)=(a.output_kind,a.output_id)
             WHERE (e.tenant_id,e.source_id)=($1,$2)
        )
        SELECT 1 FROM ancestors a JOIN engine_summary_record_coverage c
          ON a.output_kind='thread_summary' AND c.summary_id=a.output_id
          JOIN engine_memory_withheld_records w USING (tenant_id,source_id,record_id)
         WHERE (w.tenant_id,w.source_id)=($1,$2)
    );
END;
$$;
