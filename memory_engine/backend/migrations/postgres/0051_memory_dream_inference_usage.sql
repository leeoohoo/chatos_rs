-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE TABLE engine_memory_dream_inference (
    job_run_id TEXT PRIMARY KEY REFERENCES engine_job_runs(id) ON DELETE CASCADE,
    provider TEXT NOT NULL,
    model_id TEXT NOT NULL,
    requested_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    input_tokens BIGINT,
    cached_tokens BIGINT,
    output_tokens BIGINT,
    CHECK ((input_tokens IS NULL AND cached_tokens IS NULL AND output_tokens IS NULL)
        OR (input_tokens IS NOT NULL AND cached_tokens IS NOT NULL AND output_tokens IS NOT NULL
            AND input_tokens>=0 AND cached_tokens BETWEEN 0 AND input_tokens AND output_tokens>=0))
);

CREATE INDEX engine_memory_fact_created_at_idx
    ON engine_memory_fact_projections (tenant_id,source_id,created_at);
