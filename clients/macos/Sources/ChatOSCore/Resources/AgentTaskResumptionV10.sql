-- Write the continuation intent before contacting the Host. Ack and
-- reconciliation consume it in the same transaction as the publication cursor.
ALTER TABLE local_agent_direct_task_dispatches
    ADD COLUMN IF NOT EXISTS pending_resume TEXT;
CREATE INDEX IF NOT EXISTS local_agent_pending_resumptions
    ON local_agent_direct_task_dispatches(owner_user_id, graph_id) WHERE pending_resume IS NOT NULL;
CREATE INDEX IF NOT EXISTS local_agent_task_call_signature
    ON local_agent_task_calls(owner_user_id, signature);
