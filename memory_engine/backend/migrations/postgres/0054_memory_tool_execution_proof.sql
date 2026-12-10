-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- Only an eligible tool result with a known invocation can establish that a
-- completed observation is evidence for a specific execution.
CREATE FUNCTION engine_memory_verified_tool_execution(tenant TEXT, source TEXT, fact TEXT)
RETURNS TEXT LANGUAGE plpgsql STABLE AS $$
DECLARE
    observed engine_memory_fact_projections%ROWTYPE;
    next_fact TEXT := fact;
    partition TEXT;
    execution TEXT;
BEGIN
    FOR depth IN 0..5 LOOP
        SELECT f.* INTO observed FROM engine_memory_fact_projections f
         WHERE (f.tenant_id,f.source_id,f.fact_id)=($1,$2,next_fact)
           AND f.confidence='tool_evidence' AND split_part(f.searchable_text,' ',1)='completed'
           AND f.scope_kind<>'agent';
        IF NOT FOUND OR jsonb_array_length(observed.source_refs) NOT BETWEEN 1 AND 16 THEN
            RETURN NULL;
        END IF;
        IF depth=0 THEN
            partition := observed.project_partition_key;
        ELSIF observed.project_partition_key IS DISTINCT FROM partition THEN
            RETURN NULL;
        END IF;
        IF observed.output_kind='thread_summary' THEN
            WITH invocations AS (
                SELECT DISTINCT refs.id, jsonb_build_array(r.thread_id,
                    COALESCE(NULLIF(BTRIM(r.data #>> '{metadata,assistant_record_id}'),''),
                             NULLIF(BTRIM(r.data #>> '{metadata,conversation_turn_id}'),''),r.id),
                    call_id.id)::text AS identity,
                    CASE WHEN call_id.name ~ '^[A-Za-z0-9_.:-]{1,48}$' THEN call_id.name||'/' ELSE '' END AS label
                  FROM jsonb_array_elements_text(observed.source_refs) refs(id)
                  JOIN engine_summary_record_coverage c
                    ON (c.tenant_id,c.source_id,c.summary_id,c.record_id)=($1,$2,observed.output_id,refs.id)
                  JOIN engine_memory_input_records r USING (tenant_id,source_id)
                 CROSS JOIN LATERAL (SELECT NULLIF(BTRIM(COALESCE(r.data #>> '{metadata,tool_call_id}',
                             r.data #>> '{metadata,toolCallId}',r.data #>> '{metadata,tool_callId}')),'') AS id,
                             BTRIM(COALESCE(r.data #>> '{metadata,tool_name}',r.data #>> '{metadata,toolName}',
                                            r.data #>> '{metadata,source_tool_name}')) AS name) call_id
                 WHERE r.id=c.record_id AND c.status='active' AND r.role='tool' AND r.thread_id=observed.scope_key
                   AND r.project_partition_key IS NOT DISTINCT FROM observed.project_partition_key
                   AND call_id.id IS NOT NULL
                   AND r.data #>> '{metadata,success}' IS DISTINCT FROM 'false'
                   AND r.data #>> '{metadata,isError}' IS DISTINCT FROM 'true'
                   AND r.data #>> '{metadata,isStream}' IS DISTINCT FROM 'true'
            ) SELECT CASE WHEN count(DISTINCT id)=jsonb_array_length(observed.source_refs)
                                AND count(DISTINCT identity)=1
                         THEN (CASE WHEN count(DISTINCT label)=1 THEN min(label) ELSE '' END)
                              ||left(encode(sha256(convert_to(min(identity),'UTF8')),'hex'),16) END
              INTO execution FROM invocations;
            IF execution IS NOT NULL THEN RETURN execution; END IF;
        END IF;
        IF jsonb_array_length(observed.source_refs)<>1 THEN RETURN NULL; END IF;
        SELECT engine_memory_fact_input($1,$2,observed.fact_id,e.input_kind,e.input_id) INTO next_fact
          FROM engine_memory_derivation_edges e
         WHERE (e.tenant_id,e.source_id,e.output_kind,e.output_id,e.input_id)=
               ($1,$2,observed.output_kind,observed.output_id,observed.source_refs->>0)
           AND e.status='active';
        IF next_fact IS NULL THEN RETURN NULL; END IF;
    END LOOP;
    RETURN NULL;
END;
$$;

INSERT INTO engine_memory_recall_epochs(tenant_id,source_id,revision)
SELECT DISTINCT tenant_id,source_id,1 FROM engine_memory_fact_projections
 WHERE confidence='tool_evidence' AND split_part(searchable_text,' ',1)='completed'
ON CONFLICT (tenant_id,source_id) DO UPDATE SET revision=engine_memory_recall_epochs.revision+1;
