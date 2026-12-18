// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::collections::HashMap;

use chrono::{DateTime, Utc};
use serde::Deserialize;
use serde_json::Value;

use crate::models::{structured_payload, ComposeContextBlock};

#[derive(sqlx::FromRow)]
pub(super) struct RecallDocument {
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
    #[serde(default)]
    source_fact_refs: Vec<String>,
    observed_at: Option<DateTime<Utc>>,
    expires_at: Option<DateTime<Utc>>,
    #[serde(default)]
    tool_execution: Option<String>,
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
    source_fact_refs: Vec<String>,
    whole_document_reference_safe: bool,
    observed_at: Option<DateTime<Utc>>,
}

#[derive(Clone, PartialEq, Eq, Hash)]
struct RecallKey {
    partition: String,
    collection: String,
    key: String,
    value: String,
    status: String,
    expires_at: Option<DateTime<Utc>>,
}

#[derive(Default)]
pub(super) struct AcceptedFacts {
    evidence: HashMap<RecallKey, Vec<(RecallObservation, usize)>>,
    canonical_ids: HashMap<String, usize>,
    fact_ids: HashMap<String, usize>,
}

impl AcceptedFacts {
    fn matching_block(&self, candidate: &RecallObservation) -> Option<usize> {
        self.fact_ids
            .get(&candidate.id)
            .or_else(|| {
                candidate
                    .equivalent_ids
                    .iter()
                    .find_map(|id| self.fact_ids.get(id))
            })
            .or_else(|| {
                candidate
                    .canonical_id
                    .as_ref()
                    .and_then(|id| self.canonical_ids.get(id))
            })
            .copied()
            .or_else(|| {
                self.evidence
                    .get(&candidate.key)?
                    .iter()
                    .find_map(|(observation, block)| {
                        candidate.covered_by(observation).then_some(*block)
                    })
            })
    }

    pub(super) fn extend(&mut self, pending: PendingFacts, block: usize) {
        for observation in pending.0 {
            self.fact_ids.insert(observation.id.clone(), block);
            if let Some(id) = &observation.canonical_id {
                self.canonical_ids.insert(id.clone(), block);
            }
            self.evidence
                .entry(observation.key.clone())
                .or_default()
                .push((observation, block));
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
    fn covered_by(&self, other: &Self) -> bool {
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
        // A single input reference can suppress its derivative once the
        // original has been selected. A derivative cannot stand in for every
        // independent observation in a source document.
        (!self.source_refs.is_empty()
            && self.source_refs == other.source_refs
            && self.source_fact_refs == other.source_fact_refs)
            || (self.source_refs.as_slice() == [other.output_id.as_str()]
                && (self.source_fact_refs.as_slice() == [other.id.as_str()]
                    || (self.source_fact_refs.is_empty() && other.whole_document_reference_safe)))
    }
}

impl RecallBlock {
    pub(super) fn unchanged(block: ComposeContextBlock) -> Self {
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
                source_fact_refs: fact.source_fact_refs.clone(),
                observed_at: fact.observed_at,
                expires_at: fact.expires_at,
                tool_execution: fact.tool_execution.clone(),
            },
            false,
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
        whole_document_reference_safe: bool,
    ) -> Result<RecallLine, String> {
        let value = fact.fact_value.ok_or("recall fact has no typed value")?;
        let mut text = render_fact(
            &fact.fact_key,
            &fact.status,
            fact.conflicted,
            fact.corrected,
            &value,
        )?;
        if let Some(at) = fact.expires_at.filter(|_| !fact.corrected) {
            text.push_str(&format!(
                " [expires at {}]",
                at.to_rfc3339_opts(chrono::SecondsFormat::AutoSi, true)
            ));
        }
        if fact.collection == "completed" {
            if let Some(at) = fact.observed_at {
                text.push_str(&format!(
                    " [observed at {}]",
                    at.to_rfc3339_opts(chrono::SecondsFormat::AutoSi, true)
                ));
            }
            if let Some(execution) = fact.tool_execution.filter(|_| !fact.corrected) {
                text.push_str(&format!(" [verified tool execution {execution}]"));
            }
        }
        let mut source_refs = fact.source_refs;
        source_refs.sort_unstable();
        let mut source_fact_refs = fact.source_fact_refs;
        source_fact_refs.sort_unstable();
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
                    expires_at: fact.expires_at,
                },
                source_refs,
                source_fact_refs,
                whole_document_reference_safe,
                observed_at: fact.observed_at,
            }),
        })
    }

    pub(super) fn render(
        self,
        accepted: &AcceptedFacts,
        selected: &mut [ComposeContextBlock],
    ) -> (Option<ComposeContextBlock>, PendingFacts, usize) {
        let Some(sections) = self.sections else {
            return (Some(self.block), PendingFacts::default(), 0);
        };
        let mut pending = PendingFacts::default();
        let mut dropped = 0;
        let mut block = self.block;
        let mut text = Vec::new();
        let mut refs = Vec::new();
        let mut folded_refs = Vec::new();
        for section in sections {
            let mut lines = Vec::new();
            for line in section.lines {
                if let Some(fact) = line.fact {
                    if let Some(index) = accepted.matching_block(&fact) {
                        let original = &mut selected[index];
                        if original.project_partition_key == block.project_partition_key {
                            // Both observations were eligible candidates in this partition.
                            // Cite their fact and document IDs without expanding raw lineage.
                            add_reference(&mut original.source_refs, &fact.id);
                            add_reference(&mut original.source_refs, &section.source_id);
                        }
                        dropped += 1;
                        continue;
                    }
                    if pending.0.iter().any(|prior| fact.covered_by(prior)) {
                        add_reference(&mut folded_refs, &fact.id);
                        add_reference(&mut folded_refs, &section.source_id);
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
        for reference in folded_refs {
            add_reference(&mut refs, &reference);
        }
        block.source_refs = refs;
        block.text = text.join("\n\n---\n\n");
        block.estimated_tokens = super::estimate_tokens(&block.text).saturating_add(12);
        (Some(block), pending, dropped)
    }
}

fn add_reference(refs: &mut Vec<String>, reference: &str) {
    if !refs.iter().any(|existing| existing == reference) {
        refs.push(reference.to_owned());
    }
}

/// Render previously selected documents using current fact eligibility. Legacy
/// documents have no individual fact lifecycle and retain their stored text.
pub(super) fn render_recall_documents(
    blocks: Vec<ComposeContextBlock>,
    documents: &[RecallDocument],
) -> Result<Vec<RecallBlock>, String> {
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
            let mut occurrences = HashMap::new();
            for fact in &doc.facts {
                *occurrences.entry(fact.fact_key.as_str()).or_insert(0) += 1;
            }
            for fact in &doc.facts {
                if fact.fact_value.is_some() {
                    let unique = occurrences.get(fact.fact_key.as_str()) == Some(&1);
                    lines.push(RecallBlock::observation(
                        &block,
                        &doc.id,
                        fact.clone(),
                        unique,
                    )?);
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
            source_fact_refs: Vec::new(),
            observed_at: None,
            expires_at: None,
            tool_execution: None,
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
        let mut selected = Vec::new();
        let (first, pending, _) = candidate(
            "summary",
            "project:one",
            vec![fact("original", &["record-1"], json!("PASSED 91"))],
        )
        .render(&accepted, &mut selected);
        let first = first.unwrap();
        assert_eq!(first.text, "verification.result: PASSED 91");
        accepted.extend(pending, selected.len());
        selected.push(first);

        let (derived, _, removed) = candidate(
            "memory",
            "project:one",
            vec![
                fact("derived", &["summary"], json!("PASSED 91")),
                fact("independent", &["record-2"], json!("PASSED 91")),
                fact("case-sensitive", &["summary"], json!("Passed 91")),
            ],
        )
        .render(&accepted, &mut selected);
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
        assert_eq!(
            selected[0].source_refs,
            ["original", "summary", "derived", "memory"]
        );
    }

    #[test]
    fn a_derivative_selected_first_cannot_mask_independent_source_observations() {
        let mut accepted = AcceptedFacts::default();
        let mut selected = Vec::new();
        let (first, pending, _) = candidate(
            "memory",
            "project:one",
            vec![fact("derived", &["summary"], json!("PASSED 91"))],
        )
        .render(&accepted, &mut selected);
        accepted.extend(pending, selected.len());
        selected.push(first.unwrap());

        let (source, _, dropped) = candidate(
            "summary",
            "project:one",
            vec![
                fact("first-run", &["record-1"], json!("PASSED 91")),
                fact("second-run", &["record-2"], json!("PASSED 91")),
            ],
        )
        .render(&accepted, &mut selected);
        assert_eq!(dropped, 0);
        let source = source.unwrap();
        assert_eq!(source.source_refs, ["first-run", "second-run", "summary"]);
        assert_eq!(source.text.matches("PASSED 91").count(), 2);
    }

    #[test]
    fn shared_text_and_source_id_do_not_collapse_distinct_partitions_or_times() {
        let mut accepted = AcceptedFacts::default();
        let mut selected = Vec::new();
        let mut original = fact("before", &["record"], json!("PASSED 91"));
        original.observed_at = Some("2026-12-09T08:00:00Z".parse().unwrap());
        let (first, pending, _) =
            candidate("summary", "project:one", vec![original]).render(&accepted, &mut selected);
        accepted.extend(pending, selected.len());
        selected.push(first.unwrap());

        let second = fact("other-partition", &["record"], json!("PASSED 91"));
        let mut later = fact("after", &["record"], json!("PASSED 91"));
        later.observed_at = Some("2026-12-10T08:00:00Z".parse().unwrap());
        for (partition, observation) in [("project:two", second), ("project:one", later)] {
            let (kept, _, dropped) =
                candidate("latest", partition, vec![observation]).render(&accepted, &mut selected);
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
        let foreign = crate::repositories::subject_memories::insert_test_subject_memory(
            &pool,
            "project:foreign",
            "same-id",
            serde_json::from_value(json!({
                "id": output.id,
                "tenant_id": tenant,
                "source_id": source,
                "memory_type": "project_summary",
                "text": "FOREIGN PROJECT",
                "level": 0,
            }))
            .unwrap(),
        )
        .await
        .unwrap();
        assert_eq!(foreign.id, output.id);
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
                 $3,'completed verification.result placeholder',$6,'tool_evidence','2026-12-09T13:00:00Z','[\"record-1\"]',$7)",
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
        let (blocks, count) = super::super::blocks::load_frontier_blocks(
            &pool,
            &tenant,
            source,
            thread,
            Some("project:one"),
            &["project:one".to_owned()],
        )
        .await
        .unwrap();
        assert_eq!(count, 1);
        let (block, ..) = blocks
            .into_iter()
            .next()
            .unwrap()
            .render(&AcceptedFacts::default(), &mut []);
        let block = block.unwrap();
        assert_eq!(
            block.text,
            "verification.result: NEW Case [observed at 2026-12-09T13:00:00Z]"
        );
        assert!(block.source_refs.iter().any(|id| id == "current"));
        assert!(!block.source_refs.iter().any(|id| id == "obsolete"));
    }
}
