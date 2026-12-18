-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

ALTER TABLE engine_runtime_context_assertion_replays
    DROP CONSTRAINT engine_runtime_context_assertion_replays_operation_check,
    ADD CONSTRAINT engine_runtime_context_assertion_replays_operation_check CHECK (operation IN (
        'record_ingest', 'compose', 'summarize', 'repair',
        'project_history_read', 'memory_review_read', 'memory_review_write', 'memory_recall_epoch'
    ));
