-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

ALTER TABLE engine_reliability_operator_actions
    DROP CONSTRAINT engine_reliability_operator_actions_action_kind_check,
    DROP CONSTRAINT engine_reliability_operator_actions_object_kind_check,
    ADD CHECK (action_kind IN (
        'retire','restore_pending','rearm','resummarize',
        'dream_pause','dream_resume','dream_requeue','dream_withdraw'
    )),
    ADD CHECK (object_kind IN (
        'record','thread_summary','subject_memory','thread_partition','rebuild_backlog',
        'reliability_queue_item','dream_scope'
    ));
