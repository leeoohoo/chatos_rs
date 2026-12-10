-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE FUNCTION engine_memory_output_withheld(tenant TEXT, source TEXT, kind TEXT, id TEXT)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM engine_memory_withheld_outputs w
                    WHERE (w.tenant_id,w.source_id,w.output_kind,w.output_id)=(tenant,source,kind,id))
        OR CASE WHEN EXISTS (SELECT 1 FROM engine_memory_withheld_records w
                                  WHERE (w.tenant_id,w.source_id)=(tenant,source))
           THEN EXISTS (
               WITH RECURSIVE ancestors(output_kind,output_id) AS (
                   SELECT kind,id
                   UNION
                   SELECT e.input_kind,e.input_id FROM engine_memory_derivation_edges e JOIN ancestors a
                        ON (e.output_kind,e.output_id)=(a.output_kind,a.output_id)
                    WHERE (e.tenant_id,e.source_id)=(tenant,source)
               )
               SELECT 1 FROM ancestors a JOIN engine_summary_record_coverage c
                           ON a.output_kind='thread_summary' AND c.summary_id=a.output_id
                       JOIN engine_memory_withheld_records w USING (tenant_id,source_id,record_id)
                      WHERE (w.tenant_id,w.source_id)=(tenant,source)
        ) ELSE false END;
$$;

CREATE VIEW engine_memory_input_records AS
    SELECT r.* FROM engine_records r
     WHERE r.recall_eligible AND NOT EXISTS (SELECT 1 FROM engine_memory_withheld_records w
         WHERE (w.tenant_id,w.source_id,w.record_id)=(r.tenant_id,r.source_id,r.id));
CREATE VIEW engine_memory_input_summaries AS
    SELECT s.* FROM engine_summaries s
     WHERE s.recall_eligible AND NOT engine_memory_output_withheld(s.tenant_id,s.source_id,'thread_summary',s.id);
CREATE VIEW engine_memory_input_subject_memories AS
    SELECT m.* FROM engine_subject_memories m
     WHERE m.recall_eligible AND NOT engine_memory_output_withheld(m.tenant_id,m.source_id,'subject_memory',m.id);

CREATE OR REPLACE VIEW engine_memory_eligible_facts AS
    SELECT f.*
      FROM engine_memory_fact_projections f
     WHERE (f.output_kind='thread_summary' AND EXISTS (
                SELECT 1 FROM engine_memory_input_summaries s
                 WHERE (s.tenant_id,s.source_id,s.id)=(f.tenant_id,f.source_id,f.output_id)
                   AND s.status='done'))
        OR (f.output_kind='subject_memory' AND EXISTS (
                SELECT 1 FROM engine_memory_input_subject_memories m
                 WHERE (m.tenant_id,m.source_id,m.id)=(f.tenant_id,f.source_id,f.output_id)
                   AND m.status='active'));

CREATE FUNCTION engine_memory_invalidate_source_recall()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='DELETE' THEN
        PERFORM engine_memory_bump_recall_epoch(OLD.tenant_id,OLD.source_id);
    ELSE
        PERFORM engine_memory_bump_recall_epoch(NEW.tenant_id,NEW.source_id);
    END IF;
    RETURN NULL;
END;
$$;

CREATE FUNCTION engine_memory_withhold_retired_record()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF NOT NEW.recall_eligible THEN
        INSERT INTO engine_memory_withheld_records(tenant_id,source_id,record_id)
            VALUES (NEW.tenant_id,NEW.source_id,NEW.id) ON CONFLICT DO NOTHING;
    END IF;
    PERFORM engine_memory_bump_recall_epoch(NEW.tenant_id,NEW.source_id);
    RETURN NULL;
END;
$$;

CREATE TRIGGER engine_memory_recall_record_retirement
AFTER UPDATE OF recall_eligible ON engine_records FOR EACH ROW
WHEN (OLD.recall_eligible IS DISTINCT FROM NEW.recall_eligible)
EXECUTE FUNCTION engine_memory_withhold_retired_record();
CREATE TRIGGER engine_memory_recall_thread_scope
AFTER UPDATE OF recall_eligible,subject_id ON engine_threads FOR EACH ROW
WHEN ((OLD.recall_eligible,OLD.subject_id) IS DISTINCT FROM (NEW.recall_eligible,NEW.subject_id))
EXECUTE FUNCTION engine_memory_invalidate_source_recall();
CREATE TRIGGER engine_memory_recall_thread_erase
AFTER DELETE ON engine_threads FOR EACH ROW EXECUTE FUNCTION engine_memory_invalidate_source_recall();
CREATE TRIGGER engine_memory_recall_summary_change
AFTER UPDATE OF recall_eligible,status ON engine_summaries FOR EACH ROW
WHEN ((OLD.recall_eligible,OLD.status) IS DISTINCT FROM (NEW.recall_eligible,NEW.status))
EXECUTE FUNCTION engine_memory_invalidate_source_recall();
CREATE TRIGGER engine_memory_recall_subject_change
AFTER UPDATE OF recall_eligible,status ON engine_subject_memories FOR EACH ROW
WHEN ((OLD.recall_eligible,OLD.status) IS DISTINCT FROM (NEW.recall_eligible,NEW.status))
EXECUTE FUNCTION engine_memory_invalidate_source_recall();
CREATE TRIGGER engine_memory_recall_publish
AFTER UPDATE OF published_revision ON engine_memory_dream_scopes FOR EACH ROW
WHEN (OLD.published_revision IS DISTINCT FROM NEW.published_revision)
EXECUTE FUNCTION engine_memory_invalidate_source_recall();
CREATE TRIGGER engine_memory_recall_relation_change
AFTER INSERT OR UPDATE OR DELETE ON engine_memory_dream_relations FOR EACH ROW
EXECUTE FUNCTION engine_memory_invalidate_source_recall();

INSERT INTO engine_memory_withheld_records(tenant_id,source_id,record_id)
SELECT tenant_id,source_id,id FROM engine_records
 WHERE NOT recall_eligible AND retired_reason='business_delete'
ON CONFLICT DO NOTHING;
