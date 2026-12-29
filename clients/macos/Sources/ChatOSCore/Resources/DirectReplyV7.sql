-- The delivery ID is the reply generation. Only same-scope predecessors can
-- contribute context. A retired delivery is terminal even across restarts.
ALTER TABLE project_agent_deliveries
    ADD COLUMN IF NOT EXISTS superseded_by TEXT,
    DROP CONSTRAINT IF EXISTS project_agent_deliveries_status_check,
    ADD CONSTRAINT project_agent_deliveries_status_check
        CHECK(status IN ('pending','running','completed','failed','cancelled','superseded'));
ALTER TABLE local_agent_group_chat_runs
    DROP CONSTRAINT IF EXISTS local_agent_group_chat_runs_status_check,
    ADD CONSTRAINT local_agent_group_chat_runs_status_check
        CHECK(status IN ('ready','running','paused','completed','failed','needsReview','limitReached','superseded'));
CREATE INDEX IF NOT EXISTS direct_reply_predecessors
    ON project_agent_deliveries(owner_user_id, superseded_by)
    WHERE superseded_by IS NOT NULL;
