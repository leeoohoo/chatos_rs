-- The Host can publish a newer status before the retry acknowledgement.
-- Keep a separate cursor for the instruction. Never change the original grant.
ALTER TABLE local_agent_direct_task_dispatches
    ADD COLUMN IF NOT EXISTS continuation_message_id TEXT,
    ADD COLUMN IF NOT EXISTS continuation_note TEXT,
    ADD COLUMN IF NOT EXISTS continuation_version BIGINT;
