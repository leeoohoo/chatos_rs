-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

ALTER TABLE engine_memory_user_actions
    DROP CONSTRAINT engine_memory_user_actions_action_check,
    ADD CHECK (action IN ('correct','clear_correction','pin','unpin','deprioritize','restore_priority','forget'));
