-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

ALTER TABLE engine_memory_dream_scopes ADD COLUMN pending_since TIMESTAMPTZ;

-- Existing scopes have a retry schedule but no original enqueue time.
-- Leave their historical queue age unknown until a new pending cycle starts.
ALTER TABLE engine_memory_dream_scopes ALTER COLUMN pending_since SET DEFAULT now();

CREATE FUNCTION engine_memory_dream_track_pending_age() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.published_revision IS NOT DISTINCT FROM NEW.input_revision THEN
        NEW.pending_since := NULL;
    ELSIF OLD.published_revision IS NOT DISTINCT FROM OLD.input_revision THEN
        NEW.pending_since := now();
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER engine_memory_dream_pending_age
BEFORE UPDATE OF input_revision,published_revision ON engine_memory_dream_scopes
FOR EACH ROW EXECUTE FUNCTION engine_memory_dream_track_pending_age();

ALTER TABLE engine_memory_dream_versions ADD COLUMN pending_since TIMESTAMPTZ;
