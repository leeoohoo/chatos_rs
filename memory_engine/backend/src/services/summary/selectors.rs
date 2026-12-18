// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::db::Db;
use crate::models::record_summary_policy::{classify_record, RecordSummaryDisposition};
use crate::models::{EngineRecord, EngineSummary};
use crate::repositories::summaries;
use crate::services::ai_pipeline::estimate_tokens_text;

use super::render::{record_to_summary_block, summary_to_rollup_block};
use super::PendingRecordSelection;

pub(crate) fn select_pending_records_for_summary(
    records: Vec<EngineRecord>,
    token_limit: i64,
) -> PendingRecordSelection {
    select_pending_records(records, token_limit, None)
}

pub(crate) fn select_pending_records_for_forced_summary(
    records: Vec<EngineRecord>,
    token_limit: i64,
) -> PendingRecordSelection {
    let terminal =
        records
            .iter()
            .enumerate()
            .find_map(|(index, record)| match classify_record(record) {
                RecordSummaryDisposition::Terminal {
                    conversation_id, ..
                } => Some((index, record.id.clone(), conversation_id)),
                _ => None,
            });
    let Some((terminal_index, terminal_record_id, conversation_id)) = terminal else {
        return select_pending_records(records, token_limit, None);
    };
    let records = records
        .into_iter()
        .take(terminal_index + 1)
        .filter(|record| record_conversation_id(record) == Some(conversation_id.as_str()))
        .collect();
    select_pending_records(records, token_limit, Some(terminal_record_id))
}

fn select_pending_records(
    records: Vec<EngineRecord>,
    token_limit: i64,
    terminal_boundary_record_id: Option<String>,
) -> PendingRecordSelection {
    let effective_limit = token_limit;
    let mut selected = Vec::new();
    let oversized = Vec::new();
    let mut selected_token_count = 0_i64;
    let oversized_token_count = 0_i64;
    let project_subject_id = records.first().and_then(record_project_subject_id);

    let mut units: Vec<Vec<EngineRecord>> = Vec::new();
    for record in records {
        if record_project_subject_id(&record) != project_subject_id {
            break;
        }
        let turn_id = record_conversation_turn_id(&record);
        let joins_previous = turn_id.is_some()
            && units
                .last()
                .and_then(|unit| unit.last())
                .and_then(record_conversation_turn_id)
                == turn_id;
        if joins_previous {
            units.last_mut().expect("record unit exists").push(record);
        } else {
            units.push(vec![record]);
        }
    }

    for unit in units {
        let unit_tokens = unit
            .iter()
            .map(record_to_summary_block)
            .map(|block| estimate_tokens_text(block.as_str()))
            .sum::<i64>();
        if unit_tokens > effective_limit {
            if selected.is_empty() {
                selected_token_count = unit_tokens;
                selected.extend(unit);
            }
            break;
        }

        if !selected.is_empty()
            && selected_token_count.saturating_add(unit_tokens) > effective_limit
        {
            break;
        }

        selected_token_count += unit_tokens;
        selected.extend(unit);
    }

    let terminal_boundary_selected = terminal_boundary_record_id
        .as_ref()
        .is_some_and(|id| selected.iter().any(|record| &record.id == id));
    PendingRecordSelection {
        selected,
        oversized,
        selected_token_count,
        oversized_token_count,
        project_subject_id,
        terminal_boundary_record_id,
        terminal_boundary_selected,
    }
}

fn record_conversation_id(record: &EngineRecord) -> Option<&str> {
    record
        .metadata
        .as_ref()
        .and_then(|metadata| metadata.get("conversation_id"))
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

fn record_conversation_turn_id(record: &EngineRecord) -> Option<&str> {
    record
        .metadata
        .as_ref()
        .and_then(|metadata| metadata.get("conversation_turn_id"))
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

fn record_project_subject_id(record: &EngineRecord) -> Option<String> {
    let project_id = record
        .metadata
        .as_ref()
        .and_then(|metadata| metadata.get("memory_project_id"))
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())?;
    Some(if project_id.starts_with("project:") {
        project_id.to_string()
    } else {
        format!("project:{project_id}")
    })
}

pub(crate) async fn select_rollup_batch(
    db: &Db,
    tenant_id: &str,
    source_id: &str,
    thread_id: &str,
    token_limit: i64,
) -> Result<Option<(i64, String, Vec<EngineSummary>, &'static str)>, String> {
    for level in summaries::list_pending_summary_levels(db, tenant_id, source_id, thread_id).await?
    {
        let partition_keys = summaries::list_pending_summary_partition_keys_by_level(
            db, tenant_id, source_id, thread_id, level,
        )
        .await?;
        for project_partition_key in partition_keys {
            let candidates = summaries::list_pending_summaries_by_level_and_partition(
                db,
                tenant_id,
                source_id,
                thread_id,
                project_partition_key.as_str(),
                level,
            )
            .await?;
            if candidates.len() < 2 {
                continue;
            }
            if let Some((selected, reason)) =
                select_bounded_rollup_candidates(candidates, token_limit)
            {
                return Ok(Some((level, project_partition_key, selected, reason)));
            }
        }
    }

    Ok(None)
}

fn select_bounded_rollup_candidates(
    candidates: Vec<EngineSummary>,
    token_limit: i64,
) -> Option<(Vec<EngineSummary>, &'static str)> {
    if candidates.is_empty() {
        return None;
    }
    let token_sizes = candidates
        .iter()
        .map(summary_to_rollup_block)
        .map(|text| estimate_tokens_text(text.as_str()))
        .collect::<Vec<_>>();
    if token_sizes.iter().sum::<i64>() < token_limit {
        return None;
    }
    let mut selected = Vec::new();
    let mut selected_tokens = 0_i64;
    for (candidate, candidate_tokens) in candidates.into_iter().zip(token_sizes) {
        if selected.len() >= 2 && selected_tokens.saturating_add(candidate_tokens) > token_limit {
            break;
        }
        selected_tokens = selected_tokens.saturating_add(candidate_tokens);
        selected.push(candidate);
    }
    Some((selected, "model_input_capacity"))
}

#[cfg(test)]
mod tests {
    use crate::models::{EngineRecord, EngineSummary};

    use super::{
        select_bounded_rollup_candidates, select_pending_records_for_forced_summary,
        select_pending_records_for_summary, select_rollup_batch,
    };

    fn record(id: &str, content: &str) -> EngineRecord {
        EngineRecord {
            id: id.to_string(),
            thread_id: "thread".to_string(),
            tenant_id: "tenant".to_string(),
            source_id: "source".to_string(),
            external_record_id: None,
            role: "tool".to_string(),
            record_type: "message".to_string(),
            content: content.to_string(),
            structured_payload: None,
            metadata: None,
            summary_status: "pending".to_string(),
            summary_id: None,
            summarized_at: None,
            created_at: "2026-01-01T00:00:00Z".to_string(),
        }
    }

    fn project_record(id: &str, project_id: &str) -> EngineRecord {
        let mut value = record(id, "project fact");
        value.metadata = Some(serde_json::json!({"memory_project_id": project_id}));
        value
    }

    fn turn_record(id: &str, turn_id: &str, content: &str) -> EngineRecord {
        let mut value = record(id, content);
        value.metadata = Some(serde_json::json!({"conversation_turn_id": turn_id}));
        value
    }

    fn conversation_record(id: &str, conversation_id: &str, content: &str) -> EngineRecord {
        let mut value = record(id, content);
        value.metadata = Some(serde_json::json!({"conversation_id": conversation_id}));
        value
    }

    fn terminal_graph_record(id: &str, conversation_id: &str, graph_id: &str) -> EngineRecord {
        let mut value = record(id, "graph complete");
        value.metadata = Some(serde_json::json!({
            "conversation_id": conversation_id,
            "kind": "task_graph_terminal",
            "graph_id": graph_id,
        }));
        value.structured_payload = Some(serde_json::json!({
            "type": "task_graph_terminal",
            "graph_id": graph_id,
        }));
        value
    }

    fn record_tokens(record: &EngineRecord) -> i64 {
        crate::services::ai_pipeline::estimate_tokens_text(
            super::record_to_summary_block(record).as_str(),
        )
    }

    #[test]
    fn pending_selector_caps_the_cumulative_batch_instead_of_only_each_record() {
        let content = "x".repeat(2_000);
        let records = vec![
            record("record-1", content.as_str()),
            record("record-2", content.as_str()),
            record("record-3", content.as_str()),
        ];
        let token_limit = record_tokens(&records[0]) + record_tokens(&records[1]);
        let selection = select_pending_records_for_summary(records, token_limit);

        assert_eq!(selection.selected.len(), 2);
        assert!(selection.selected_token_count <= token_limit);
        assert!(selection.oversized.is_empty());
    }

    #[test]
    fn pending_selector_never_mixes_project_segments() {
        let selection = select_pending_records_for_summary(
            vec![
                project_record("project-a-1", "a"),
                project_record("project-a-2", "a"),
                project_record("project-b-1", "b"),
            ],
            10_000,
        );

        assert_eq!(selection.project_subject_id.as_deref(), Some("project:a"));
        assert_eq!(selection.selected.len(), 2);
        assert_eq!(selection.selected[0].id, "project-a-1");
        assert_eq!(selection.selected[1].id, "project-a-2");
    }

    #[test]
    fn pending_selector_does_not_split_a_conversation_turn() {
        let prior = turn_record("prior", "turn-1", "prior");
        let call = turn_record("call", "turn-2", &"c".repeat(300));
        let result = turn_record("result", "turn-2", &"r".repeat(300));
        let final_output = turn_record("final", "turn-2", &"f".repeat(300));
        let token_limit = record_tokens(&prior) + record_tokens(&call) + record_tokens(&result);

        let selection = select_pending_records_for_summary(
            vec![prior, call, result, final_output],
            token_limit,
        );

        assert_eq!(
            selection
                .selected
                .iter()
                .map(|record| record.id.as_str())
                .collect::<Vec<_>>(),
            vec!["prior"]
        );
    }

    #[test]
    fn pending_selector_keeps_an_oversized_first_turn_atomic() {
        let call = turn_record("call", "turn-1", &"c".repeat(300));
        let result = turn_record("result", "turn-1", &"r".repeat(300));
        let token_limit = record_tokens(&call);

        let selection = select_pending_records_for_summary(vec![call, result], token_limit);

        assert_eq!(selection.selected.len(), 2);
        assert!(selection.selected_token_count > token_limit);
    }

    #[test]
    fn forced_selector_isolates_the_terminal_conversation_on_a_shared_thread() {
        let selection = select_pending_records_for_forced_summary(
            vec![
                conversation_record("a-1", "conversation-a", "a"),
                conversation_record("b-1", "conversation-b", "b"),
                conversation_record("a-2", "conversation-a", "a2"),
                terminal_graph_record("a-terminal", "conversation-a", "graph-a"),
                conversation_record("b-2", "conversation-b", "b2"),
            ],
            10_000,
        );

        assert_eq!(
            selection
                .selected
                .iter()
                .map(|record| record.id.as_str())
                .collect::<Vec<_>>(),
            ["a-1", "a-2", "a-terminal"]
        );
        assert_eq!(
            selection.terminal_boundary_record_id.as_deref(),
            Some("a-terminal")
        );
        assert!(selection.terminal_boundary_selected);
    }

    #[test]
    fn forced_selector_reports_when_capacity_requires_another_batch() {
        let first = conversation_record("a-1", "conversation-a", &"x".repeat(2_000));
        let terminal = terminal_graph_record("a-terminal", "conversation-a", "graph-a");
        let token_limit = record_tokens(&first);
        let selection =
            select_pending_records_for_forced_summary(vec![first, terminal], token_limit);

        assert_eq!(selection.selected.len(), 1);
        assert_eq!(selection.selected[0].id, "a-1");
        assert!(!selection.terminal_boundary_selected);
        assert_eq!(
            selection.terminal_boundary_record_id.as_deref(),
            Some("a-terminal")
        );
    }

    #[test]
    fn rollup_selects_at_least_two_sources_and_pipeline_chunks_oversized_sources() {
        let candidates = (0..4)
            .map(|idx| EngineSummary {
                id: format!("sum-{idx}"),
                tenant_id: "tenant".to_string(),
                source_id: "source".to_string(),
                thread_id: "thread".to_string(),
                subject_id: "subject".to_string(),
                summary_type: "thread_incremental".to_string(),
                level: 0,
                source_digest: None,
                summary_text: "x".repeat(4_000),
                source_record_start_id: None,
                source_record_end_id: None,
                source_record_count: 1,
                status: "done".to_string(),
                rollup_status: "pending".to_string(),
                rollup_summary_id: None,
                rolled_up_at: None,
                subject_memory_summarized: 0,
                subject_memory_summarized_at: None,
                metadata: None,
                payload_schema: None,
                structured_payload: None,
                created_at: "2026-01-01T00:00:00Z".to_string(),
                updated_at: "2026-01-01T00:00:00Z".to_string(),
            })
            .collect::<Vec<_>>();

        let (selected, reason) =
            select_bounded_rollup_candidates(candidates, 1_500).expect("token trigger");
        assert_eq!(reason, "model_input_capacity");
        assert_eq!(selected.len(), 2);
    }

    #[test]
    fn selector_reference_kept_for_compile() {
        let _ = select_rollup_batch;
    }
}
