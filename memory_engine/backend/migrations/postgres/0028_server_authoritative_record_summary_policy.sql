-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- The application performs the data rewrite because token accounting and the
-- terminal classifier are Rust contracts. This table makes that rewrite
-- transactional and exactly-once across concurrently starting replicas.
UPDATE engine_records
   SET summary_status=CASE
           WHEN NULLIF(BTRIM(summary_status),'') IS NULL THEN 'pending'
           ELSE 'ignored'
       END,
       summary_id=NULL,
       summary_job_run_id=NULL,
       summary_started_at=NULL,
       data=jsonb_set(
           jsonb_set(
               jsonb_set(data,'{summary_id}','null'::jsonb,true),
               '{summarized_at}','null'::jsonb,true
           ),
           '{summary_status}',
           to_jsonb((CASE
               WHEN NULLIF(BTRIM(summary_status),'') IS NULL THEN 'pending'
               ELSE 'ignored'
           END)::text),
           true
       )
 WHERE summary_status NOT IN ('pending','ignored','summarizing','summarized','retired');

ALTER TABLE engine_records
    ADD CONSTRAINT engine_records_summary_status_check
    CHECK (summary_status IN ('pending','ignored','summarizing','summarized','retired'));

CREATE TABLE engine_record_summary_policy_migrations (
    policy_revision TEXT PRIMARY KEY,
    status TEXT NOT NULL CHECK (status IN ('running','completed')),
    changed_record_count BIGINT NOT NULL DEFAULT 0 CHECK (changed_record_count >= 0),
    started_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    completed_at TIMESTAMPTZ NULL
);
