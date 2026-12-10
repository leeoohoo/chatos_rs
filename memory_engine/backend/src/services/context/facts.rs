// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::collections::HashMap;

use chrono::{DateTime, Utc};
use serde::Deserialize;
use serde_json::Value;

use crate::db::Db;
use crate::models::{structured_payload, ComposeContextBlock};

#[derive(sqlx::FromRow)]
struct RecallDocument {
    id: String,
    payload_schema: Option<String>,
    current_goal: Option<String>,
    archived_text: Option<String>,
    #[sqlx(json)]
    facts: Vec<RecallFact>,
}

#[derive(Clone, Deserialize)]
struct RecallFact {
    fact_id: String,
    fact_key: String,
    collection: String,
    status: String,
    canonical_id: Option<String>,
    equivalent_ids: Vec<String>,
    conflicted: bool,
    corrected: bool,
    fact_value: Option<Value>,
    source_refs: Vec<String>,
    observed_at: Option<DateTime<Utc>>,
}

pub(super) struct RecallBlock {
    pub(super) block: ComposeContextBlock,
    sections: Option<Vec<RecallSection>>,
}

struct RecallSection {
    source_id: String,
    source_refs: Vec<String>,
    lines: Vec<RecallLine>,
}

struct RecallLine {
    text: String,
    fact: Option<RecallObservation>,
}

#[derive(Clone)]
struct RecallObservation {
    id: String,
    output_id: String,
    canonical_id: Option<String>,
    equivalent_ids: Vec<String>,
    key: RecallKey,
    source_refs: Vec<String>,
    observed_at: Option<DateTime<Utc>>,
}

#[derive(Clone, PartialEq, Eq, Hash)]
struct RecallKey {
    partition: String,
    collection: String,
    key: String,
    value: String,
    status: String,
}

#[derive(Default)]
pub(super) struct AcceptedFacts {
    evidence: HashMap<RecallKey, Vec<RecallObservation>>,
    canonical_ids: std::collections::HashSet<String>,
    fact_ids: std::collections::HashSet<String>,
}

impl AcceptedFacts {
    fn contains(&self, candidate: &RecallObservation) -> bool {
        self.fact_ids.contains(&candidate.id)
            || candidate
                .equivalent_ids
                .iter()
                .any(|id| self.fact_ids.contains(id))
            || candidate
                .canonical_id
                .as_ref()
                .is_some_and(|id| self.canonical_ids.contains(id))
            || self
                .evidence
                .get(&candidate.key)
                .is_some_and(|observations| {
                    observations
                        .iter()
                        .any(|previous| previous.same_fact(candidate))
                })
    }

    pub(super) fn extend(&mut self, pending: PendingFacts) {
        for observation in pending.0 {
            self.fact_ids.insert(observation.id.clone());
            if let Some(id) = &observation.canonical_id {
                self.canonical_ids.insert(id.clone());
            }
            self.evidence
                .entry(observation.key.clone())
                .or_default()
                .push(observation);
        }
    }
}

#[derive(Default)]
pub(super) struct PendingFacts(Vec<RecallObservation>);

impl PendingFacts {
    pub(super) fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

impl RecallObservation {
    fn same_fact(&self, other: &Self) -> bool {
        if self.id == other.id {
            return true;
        }
        if self.equivalent_ids.contains(&other.id) || other.equivalent_ids.contains(&self.id) {
            return true;
        }
        if self.canonical_id.is_some() && self.canonical_id == other.canonical_id {
            return true;
        }
        if self.key != other.key
            || matches!((self.observed_at, other.observed_at), (Some(a), Some(b)) if a != b)
        {
            return false;
        }
        // Repeated executions can report identical values. Require shared
        // evidence or a direct, single-input derivation before collapsing them.
        (!self.source_refs.is_empty() && self.source_refs == other.source_refs)
            || self.source_refs.as_slice() == [other.output_id.as_str()]
            || other.source_refs.as_slice() == [self.output_id.as_str()]
    }
}

impl RecallBlock {
    fn unchanged(block: ComposeContextBlock) -> Self {
        Self {
            block,
            sections: None,
        }
    }

    pub(super) fn from_fact(
        mut block: ComposeContextBlock,
        fact: &crate::repositories::memory_facts::RelevantMemoryFact,
    ) -> Result<Self, String> {
        let Some(value) = fact.fact_value.as_ref() else {
            return Ok(Self::unchanged(block));
        };
        let collection = fact.searchable_text.split(' ').next().unwrap_or_default();
        let observation = Self::observation(
            &block,
            &fact.output_id,
            RecallFact {
                fact_id: fact.fact_id.clone(),
                fact_key: fact.fact_key.clone(),
                collection: collection.to_owned(),
                status: fact.status.clone(),
                canonical_id: fact.canonical_id.clone(),
                equivalent_ids: fact.equivalent_ids.clone(),
                conflicted: fact.conflicted,
                corrected: fact.corrected,
                fact_value: Some(value.0.clone()),
                source_refs: fact.source_refs.clone(),
                observed_at: fact.observed_at,
            },
        )?;
        block.estimated_tokens = super::estimate_tokens(&observation.text).saturating_add(12);
        block.text.clone_from(&observation.text);
        let source_refs = if fact.scope_kind == "agent" {
            Vec::new()
        } else {
            fact.source_refs.clone()
        };
        Ok(Self {
            block,
            sections: Some(vec![RecallSection {
                source_id: fact.output_id.clone(),
                source_refs,
                lines: vec![observation],
            }]),
        })
    }

    fn observation(
        block: &ComposeContextBlock,
        output_id: &str,
        fact: RecallFact,
    ) -> Result<RecallLine, String> {
        let value = fact.fact_value.ok_or("recall fact has no typed value")?;
        let text = render_fact(
            &fact.fact_key,
            &fact.status,
            fact.conflicted,
            fact.corrected,
            &value,
        )?;
        let mut source_refs = fact.source_refs;
        source_refs.sort_unstable();
        Ok(RecallLine {
            text,
            fact: Some(RecallObservation {
                id: fact.fact_id,
                output_id: output_id.to_owned(),
                canonical_id: fact.canonical_id,
                equivalent_ids: fact.equivalent_ids,
                key: RecallKey {
                    partition: block.project_partition_key.clone(),
                    collection: fact.collection,
                    key: fact.fact_key,
                    value: serde_json::to_string(&value).map_err(|error| error.to_string())?,
                    status: fact.status,
                },
                source_refs,
                observed_at: fact.observed_at,
            }),
        })
    }

    pub(super) fn render(
        self,
        accepted: &AcceptedFacts,
    ) -> (Option<ComposeContextBlock>, PendingFacts, usize) {
        let Some(sections) = self.sections else {
            return (Some(self.block), PendingFacts::default(), 0);
        };
        let mut pending = PendingFacts::default();
        let mut dropped = 0;
        let mut block = self.block;
        let mut text = Vec::new();
        let mut refs = Vec::new();
        for section in sections {
            let mut lines = Vec::new();
            for line in section.lines {
                if let Some(fact) = line.fact {
                    if accepted.contains(&fact)
                        || pending.0.iter().any(|prior| prior.same_fact(&fact))
                    {
                        dropped += 1;
                        continue;
                    }
                    refs.push(fact.id.clone());
                    pending.0.push(fact);
                }
                lines.push(line.text);
            }
            if !lines.is_empty() {
                text.push(lines.join("\n"));
                refs.push(section.source_id);
                refs.extend(section.source_refs);
            }
        }
        if text.is_empty() {
            return (None, pending, dropped);
        }
        block.source_refs = refs;
        block.text = text.join("\n\n---\n\n");
        block.estimated_tokens = super::estimate_tokens(&block.text).saturating_add(12);
        (Some(block), pending, dropped)
    }
}

/// Render previously selected documents using current fact eligibility. Legacy
/// documents have no individual fact lifecycle and retain their stored text.
pub(super) async fn render_recall_documents(
    db: &Db,
    tenant_id: &str,
    source_id: &str,
    blocks: Vec<ComposeContextBlock>,
) -> Result<Vec<RecallBlock>, String> {
    let ids: Vec<&str> = blocks
        .iter()
        .flat_map(|block| block.source_refs.iter().map(String::as_str))
        .collect();
    if ids.is_empty() {
        return Ok(blocks.into_iter().map(RecallBlock::unchanged).collect());
    }
    let documents = sqlx::query_as::<_, RecallDocument>(
        "WITH documents AS ( \
             SELECT id,'thread_summary' AS kind,payload_schema,structured_payload, \
                    data->>'summary_text' AS archived_text \
             FROM engine_memory_input_summaries \
             WHERE tenant_id=$1 AND source_id=$2 AND id=ANY($3) AND status='done' AND recall_eligible \
             UNION ALL \
             SELECT id,'subject_memory',payload_schema,structured_payload, \
                    format('[subject_id=%s][memory_type=%s][level=%s][memory_key=%s]%s%s', \
                           subject_id,memory_type,level,memory_key,chr(10),data->>'text') \
             FROM engine_memory_input_subject_memories \
             WHERE tenant_id=$1 AND source_id=$2 AND id=ANY($3) AND status='active' AND recall_eligible \
         ) SELECT d.id,COALESCE(d.payload_schema,d.structured_payload->>'schema_version') AS payload_schema, \
                  CASE WHEN d.kind='subject_memory' AND EXISTS (SELECT 1 FROM engine_subject_memories m \
                          WHERE (m.tenant_id,m.source_id,m.id)=($1,$2,d.id) AND m.memory_type='agent_memory') THEN NULL \
                       WHEN EXISTS (SELECT 1 FROM engine_memory_fact_projections prior \
                         LEFT JOIN engine_memory_user_fact_controls c USING (tenant_id,source_id,fact_id) \
                         WHERE (prior.tenant_id,prior.source_id,prior.output_kind,prior.output_id)=($1,$2,d.kind,d.id) \
                           AND (c.corrected_value IS NOT NULL OR prior.status='superseded' \
                             OR EXISTS (SELECT 1 FROM engine_memory_recall_relations r \
                               WHERE (r.tenant_id,r.source_id,r.from_fact_id)=($1,$2,prior.fact_id) \
                                 AND r.relation='state_change'))) THEN NULL \
                       ELSE d.structured_payload->>'current_goal' END AS current_goal,d.archived_text, \
                  COALESCE(f.facts,'[]'::jsonb) AS facts \
             FROM documents d \
             LEFT JOIN LATERAL ( \
                 SELECT jsonb_agg(jsonb_build_object('fact_id',fact.fact_id,'fact_key',fact.fact_key, \
                            'collection',split_part(fact.searchable_text,' ',1),'status',fact.status, \
                            'fact_value',COALESCE(to_jsonb(control.corrected_value),fact.fact_value), \
                            'corrected',control.corrected_value IS NOT NULL,'source_refs',fact.source_refs, \
                            'observed_at',fact.observed_at,'canonical_id',dream.canonical_id, \
                            'equivalent_ids',annotation.equivalent_ids,'conflicted',annotation.conflicted) \
                            ORDER BY fact.fact_key,fact.fact_id) AS facts \
                  FROM engine_memory_dream_recall_facts fact \
                  LEFT JOIN engine_memory_dream_current_members dream USING (tenant_id,source_id,fact_id) \
                  LEFT JOIN engine_memory_user_fact_controls control USING (tenant_id,source_id,fact_id) \
                  CROSS JOIN LATERAL engine_memory_recall_annotation(fact.tenant_id,fact.source_id,fact.fact_id) annotation \
                  WHERE fact.tenant_id=$1 AND fact.source_id=$2 AND fact.output_kind=d.kind \
                    AND fact.output_id=d.id AND NOT COALESCE(control.deprioritized,false) \
                    AND (fact.scope_kind<>'agent' OR control.pinned OR control.corrected_value IS NOT NULL \
                      OR EXISTS (SELECT 1 FROM engine_memory_agent_stable_experiences experience \
                        WHERE (experience.tenant_id,experience.source_id,experience.fact_id)= \
                              (fact.tenant_id,fact.source_id,fact.fact_id))) \
             ) f ON d.payload_schema IS NOT NULL OR d.structured_payload IS NOT NULL",
    )
    .bind(tenant_id)
    .bind(source_id)
    .bind(ids)
    .fetch_all(db)
    .await
    .map_err(|error| error.to_string())?;
    let by_id: HashMap<&str, &RecallDocument> =
        documents.iter().map(|doc| (doc.id.as_str(), doc)).collect();
    blocks
        .into_iter()
        .filter_map(|block| render_block(block, &by_id).transpose())
        .collect()
}

fn render_block(
    block: ComposeContextBlock,
    by_id: &HashMap<&str, &RecallDocument>,
) -> Result<Option<RecallBlock>, String> {
    let source_documents: Vec<&RecallDocument> = block
        .source_refs
        .iter()
        .filter_map(|id| by_id.get(id.as_str()).copied())
        .collect();
    if source_documents.len() == block.source_refs.len()
        && source_documents
            .iter()
            .all(|doc| doc.payload_schema.is_none())
    {
        return Ok(Some(RecallBlock::unchanged(block)));
    }

    let mut sections = Vec::new();
    for doc in source_documents {
        let mut lines = Vec::new();
        if doc.payload_schema.is_none() {
            if let Some(text) = doc
                .archived_text
                .as_deref()
                .filter(|text| !text.trim().is_empty())
            {
                lines.push(RecallLine {
                    text: text.to_owned(),
                    fact: None,
                });
            }
        } else {
            if let Some(goal) = doc
                .current_goal
                .as_deref()
                .filter(|goal| !goal.trim().is_empty())
            {
                lines.push(RecallLine {
                    text: format!("current_goal: {goal}"),
                    fact: None,
                });
            }
            for fact in &doc.facts {
                if fact.fact_value.is_some() {
                    lines.push(RecallBlock::observation(&block, &doc.id, fact.clone())?);
                }
            }
        }
        if !lines.is_empty() {
            sections.push(RecallSection {
                source_id: doc.id.clone(),
                source_refs: Vec::new(),
                lines,
            });
        }
    }
    if sections.is_empty() {
        return Ok(None);
    }
    Ok(Some(RecallBlock {
        block,
        sections: Some(sections),
    }))
}

fn render_fact(
    key: &str,
    status: &str,
    conflicted: bool,
    corrected: bool,
    value: &Value,
) -> Result<String, String> {
    let uncertainty = if corrected {
        " [user correction]"
    } else if conflicted {
        " [unresolved conflict]"
    } else if status == "uncertain" {
        " [uncertain]"
    } else {
        ""
    };
    Ok(format!(
        "{key}{uncertainty}: {}",
        structured_payload::render_value(value)?
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn fact(id: &str, refs: &[&str], value: Value) -> RecallFact {
        RecallFact {
            fact_id: id.to_owned(),
            fact_key: "verification.result".to_owned(),
            collection: "completed".to_owned(),
            status: "active".to_owned(),
            canonical_id: None,
            equivalent_ids: Vec::new(),
            conflicted: false,
            corrected: false,
            fact_value: Some(value),
            source_refs: refs
                .iter()
                .map(|reference| (*reference).to_owned())
                .collect(),
            observed_at: None,
        }
    }

    fn candidate(output: &str, partition: &str, facts: Vec<RecallFact>) -> RecallBlock {
        let block = ComposeContextBlock {
            project_partition_key: partition.to_owned(),
            source_refs: vec![output.to_owned()],
            ..Default::default()
        };
        let document = RecallDocument {
            id: output.to_owned(),
            payload_schema: Some(structured_payload::MEMORY_PAYLOAD_SCHEMA.to_owned()),
            current_goal: None,
            archived_text: Some("superseded content".to_owned()),
            facts,
        };
        render_block(block, &HashMap::from([(output, &document)]))
            .unwrap()
            .unwrap()
    }

    #[test]
    fn collapse_a_fact_repeated_by_its_derivative_but_keep_independent_evidence() {
        let mut accepted = AcceptedFacts::default();
        let (first, pending, _) = candidate(
            "summary",
            "project:one",
            vec![fact("original", &["record-1"], json!("PASSED 91"))],
        )
        .render(&accepted);
        assert_eq!(first.unwrap().text, "verification.result: PASSED 91");
        accepted.extend(pending);

        let (derived, _, removed) = candidate(
            "memory",
            "project:one",
            vec![
                fact("derived", &["summary"], json!("PASSED 91")),
                fact("independent", &["record-2"], json!("PASSED 91")),
                fact("case-sensitive", &["summary"], json!("Passed 91")),
            ],
        )
        .render(&accepted);
        assert_eq!(removed, 1);
        let derived = derived.unwrap();
        assert_eq!(
            derived.text,
            "verification.result: PASSED 91\nverification.result: Passed 91"
        );
        assert_eq!(
            derived.source_refs,
            ["independent", "case-sensitive", "memory"]
        );
    }

    #[test]
    fn shared_text_and_source_id_do_not_collapse_distinct_partitions_or_times() {
        let mut accepted = AcceptedFacts::default();
        let mut original = fact("before", &["record"], json!("PASSED 91"));
        original.observed_at = Some("2026-12-09T08:00:00Z".parse().unwrap());
        let (_, pending, _) = candidate("summary", "project:one", vec![original]).render(&accepted);
        accepted.extend(pending);

        let second = fact("other-partition", &["record"], json!("PASSED 91"));
        let mut later = fact("after", &["record"], json!("PASSED 91"));
        later.observed_at = Some("2026-12-10T08:00:00Z".parse().unwrap());
        for (partition, observation) in [("project:two", second), ("project:one", later)] {
            let (kept, _, dropped) =
                candidate("latest", partition, vec![observation]).render(&accepted);
            assert_eq!(dropped, 0);
            assert!(kept.is_some());
        }
    }

    #[test]
    fn a_structured_document_without_eligible_facts_does_not_replay_stored_text() {
        let block = ComposeContextBlock {
            source_refs: vec!["summary".to_owned()],
            text: "superseded content".to_owned(),
            ..Default::default()
        };
        let doc = RecallDocument {
            id: "summary".to_owned(),
            payload_schema: Some(structured_payload::MEMORY_PAYLOAD_SCHEMA.to_owned()),
            current_goal: None,
            archived_text: Some(block.text.clone()),
            facts: Vec::new(),
        };
        assert!(render_block(block, &HashMap::from([("summary", &doc)]))
            .unwrap()
            .is_none());
    }

    #[tokio::test]
    async fn postgres_recall_renders_live_fact_values_and_hides_superseded_values() {
        let Ok(url) = std::env::var("MEMORY_ENGINE_DATABASE_URL") else {
            return;
        };
        let pool = sqlx::PgPool::connect(&url).await.unwrap();
        let tenant = format!("dream-contract-{}", uuid::Uuid::new_v4());
        let source = "dream-contract";
        let thread = "dream-thread";
        let subject = "agent:dream";
        crate::repositories::threads::upsert_thread(
            &pool,
            thread,
            crate::models::UpsertThreadRequest {
                tenant_id: tenant.clone(),
                source_id: source.to_owned(),
                subject_id: subject.to_owned(),
                thread_type: "client_agent".to_owned(),
                external_thread_id: None,
                title: None,
                labels: None,
                metadata: None,
                status: None,
                created_at: None,
                updated_at: None,
                archived_at: None,
            },
        )
        .await
        .unwrap();
        let output = crate::repositories::summaries::insert_test_thread_summary(
            &pool,
            &tenant,
            source,
            thread,
            subject,
            "OLD CASE",
            None,
            None,
            1,
            Some("project:one"),
        )
        .await
        .unwrap();
        sqlx::query(
            "UPDATE engine_summaries SET payload_schema=$4,structured_payload=$5 \
             WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
        )
        .bind(&tenant)
        .bind(source)
        .bind(&output.id)
        .bind(structured_payload::MEMORY_PAYLOAD_SCHEMA)
        .bind(sqlx::types::Json(
            json!({"current_goal": "verify the build"}),
        ))
        .execute(&pool)
        .await
        .unwrap();
        for (id, status, value) in [
            ("current", "active", "NEW Case"),
            ("obsolete", "superseded", "OLD CASE"),
        ] {
            sqlx::query(
                "INSERT INTO engine_memory_fact_projections(tenant_id,source_id,fact_id,output_kind, \
                 output_id,scope_kind,scope_key,project_partition_key,fact_key,normalized_value_hash, \
                 searchable_text,status,confidence,observed_at,source_refs,fact_value) \
                 VALUES($1,$2,$3,'thread_summary',$4,'thread',$5,'project:one','verification.result', \
                 $3,'completed verification.result placeholder',$6,'tool_evidence',now(),'[\"record-1\"]',$7)",
            )
            .bind(&tenant)
            .bind(source)
            .bind(id)
            .bind(&output.id)
            .bind(thread)
            .bind(status)
            .bind(sqlx::types::Json(json!(value)))
            .execute(&pool)
            .await
            .unwrap();
        }
        let blocks = render_recall_documents(
            &pool,
            &tenant,
            source,
            vec![ComposeContextBlock {
                source_refs: vec![output.id],
                project_partition_key: "project:one".to_owned(),
                text: "OLD CASE".to_owned(),
                ..Default::default()
            }],
        )
        .await
        .unwrap();
        let (block, ..) = blocks
            .into_iter()
            .next()
            .unwrap()
            .render(&AcceptedFacts::default());
        let block = block.unwrap();
        assert_eq!(block.text, "verification.result: NEW Case");
        assert!(block.source_refs.iter().any(|id| id == "current"));
        assert!(!block.source_refs.iter().any(|id| id == "obsolete"));
    }
}
