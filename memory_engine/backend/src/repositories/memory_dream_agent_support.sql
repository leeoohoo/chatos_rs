-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

INSERT INTO engine_memory_agent_experience_support(tenant_id,source_id,scope_id,input_revision,fact_id,record_id)
SELECT member.tenant_id,member.source_id,member.scope_id,member.input_revision,member.fact_id,r.id
  FROM engine_memory_dream_members member
  JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id)
  JOIN engine_memory_eligible_facts f USING (tenant_id,source_id,fact_id)
  JOIN engine_subject_memories m ON (m.tenant_id,m.source_id,m.id)=(f.tenant_id,f.source_id,f.output_id)
  CROSS JOIN LATERAL unnest(engine_memory_dream_evidence_origins(f.tenant_id,f.source_id,f.fact_id)) origin(id)
  JOIN engine_memory_input_records r ON (r.tenant_id,r.source_id,r.id)=(f.tenant_id,f.source_id,origin.id)
  JOIN engine_threads t ON (t.tenant_id,t.source_id,t.id)=(r.tenant_id,r.source_id,r.thread_id)
 WHERE member.scope_id=$1 AND member.input_revision=$2 AND s.scope_kind='agent'
   AND f.status='active' AND f.output_kind='subject_memory' AND m.memory_type='agent_memory'
   AND NOT EXISTS (SELECT 1 FROM engine_memory_fact_expirations expiry
                    WHERE (expiry.tenant_id,expiry.source_id,expiry.fact_id)=(f.tenant_id,f.source_id,f.fact_id))
   AND m.subject_id=s.scope_key AND m.generation_profile=$3
   AND split_part(f.searchable_text,' ',1) IN ('stable_preferences','constraints','decisions')
   AND t.recall_eligible AND t.subject_id=s.scope_key
