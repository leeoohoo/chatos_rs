-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE TABLE engine_memory_agent_experience_support (
    tenant_id TEXT NOT NULL,
    source_id TEXT NOT NULL,
    scope_id BIGINT NOT NULL,
    input_revision BIGINT NOT NULL,
    fact_id TEXT NOT NULL,
    record_id TEXT NOT NULL,
    PRIMARY KEY (tenant_id,source_id,scope_id,input_revision,fact_id,record_id),
    FOREIGN KEY (tenant_id,source_id,scope_id,input_revision,fact_id)
        REFERENCES engine_memory_dream_members(tenant_id,source_id,scope_id,input_revision,fact_id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id,source_id,record_id)
        REFERENCES engine_records(tenant_id,source_id,id) ON DELETE CASCADE
);

CREATE INDEX engine_memory_experience_fact_idx
    ON engine_memory_agent_experience_support(tenant_id,source_id,fact_id);
CREATE INDEX engine_memory_experience_record_idx
    ON engine_memory_agent_experience_support(tenant_id,source_id,record_id);

-- A single explicit unpartitioned preference is durable. Other experience
-- requires independent events, including evidence across scopes when the
-- original observations came from projects.
CREATE VIEW engine_memory_agent_stable_experiences AS
    SELECT support.tenant_id,support.source_id,support.fact_id
      FROM engine_memory_agent_experience_support support
      JOIN engine_memory_dream_scopes s
        ON (s.tenant_id,s.source_id,s.scope_id,s.published_revision)=
           (support.tenant_id,support.source_id,support.scope_id,support.input_revision)
      JOIN engine_memory_fact_projections f
        ON (f.tenant_id,f.source_id,f.fact_id)=(support.tenant_id,support.source_id,support.fact_id)
      JOIN engine_memory_input_records r
        ON (r.tenant_id,r.source_id,r.id)=(support.tenant_id,support.source_id,support.record_id)
      JOIN engine_threads t
        ON (t.tenant_id,t.source_id,t.id)=(r.tenant_id,r.source_id,r.thread_id)
     WHERE s.scope_kind='agent' AND t.recall_eligible AND t.subject_id=s.scope_key
     GROUP BY support.tenant_id,support.source_id,support.fact_id
    HAVING bool_or(f.confidence='explicit_user' AND r.role='user'
                   AND r.project_partition_key='__none__'
                   AND split_part(f.searchable_text,' ',1)='stable_preferences')
       OR (count(DISTINCT COALESCE(
                  NULLIF(r.data #>> '{metadata,conversation_turn_id}',''),
                  NULLIF(r.data #>> '{metadata,conversation_id}',''),r.thread_id))>=2
           AND (bool_and(r.project_partition_key='__none__')
             OR count(DISTINCT r.project_partition_key)>=2));

UPDATE engine_memory_dream_scopes
   SET input_revision=input_revision+1,ready_at=now(),lease_token=NULL,lease_expires_at=NULL
 WHERE scope_kind='agent';
