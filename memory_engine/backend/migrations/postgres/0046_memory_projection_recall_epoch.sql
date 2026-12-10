-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- Fact eligibility can change before the asynchronous scope publication
-- catches up. Fence the affected source at the projection write itself.
CREATE FUNCTION engine_memory_invalidate_new_projections()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    PERFORM engine_memory_bump_recall_epoch(affected.tenant_id,affected.source_id)
      FROM (SELECT DISTINCT tenant_id,source_id FROM changed_rows ORDER BY tenant_id,source_id) affected;
    RETURN NULL;
END;
$$;

CREATE FUNCTION engine_memory_invalidate_changed_projections()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    PERFORM engine_memory_bump_recall_epoch(affected.tenant_id,affected.source_id)
      FROM (
          SELECT DISTINCT COALESCE(a.tenant_id,b.tenant_id) AS tenant_id,
                          COALESCE(a.source_id,b.source_id) AS source_id
            FROM old_rows a FULL JOIN new_rows b USING (tenant_id,source_id,fact_id)
           WHERE a IS DISTINCT FROM b
           ORDER BY tenant_id,source_id
      ) affected;
    RETURN NULL;
END;
$$;

CREATE TRIGGER engine_memory_recall_projection_insert
AFTER INSERT ON engine_memory_fact_projections
REFERENCING NEW TABLE AS changed_rows
FOR EACH STATEMENT EXECUTE FUNCTION engine_memory_invalidate_new_projections();
CREATE TRIGGER engine_memory_recall_projection_update
AFTER UPDATE ON engine_memory_fact_projections
REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
FOR EACH STATEMENT EXECUTE FUNCTION engine_memory_invalidate_changed_projections();
CREATE TRIGGER engine_memory_recall_projection_delete
AFTER DELETE ON engine_memory_fact_projections
REFERENCING OLD TABLE AS changed_rows
FOR EACH STATEMENT EXECUTE FUNCTION engine_memory_invalidate_new_projections();

DROP TRIGGER engine_memory_recall_thread_scope ON engine_threads;
CREATE TRIGGER engine_memory_recall_thread_scope
AFTER UPDATE OF recall_eligible,subject_id,data ON engine_threads FOR EACH ROW
WHEN ((OLD.recall_eligible,OLD.subject_id,OLD.data->'labels')
   IS DISTINCT FROM (NEW.recall_eligible,NEW.subject_id,NEW.data->'labels'))
EXECUTE FUNCTION engine_memory_invalidate_source_recall();

-- Existing caches may contain relationships admitted by the earlier policy.
-- Advance their fence atomically with the new recall rules.
INSERT INTO engine_memory_recall_epochs(tenant_id,source_id,revision)
SELECT DISTINCT tenant_id,source_id,1 FROM engine_threads WHERE recall_eligible
ON CONFLICT (tenant_id,source_id) DO UPDATE
   SET revision=engine_memory_recall_epochs.revision+1;
