// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::collections::BTreeMap;

use sqlx::types::Json;

use crate::db::Db;
use crate::models::{
    ComposeContextBlock, ComposeContextRequest, EngineSubjectMemory, EngineSummary, EngineThread,
};
use crate::repositories::{memory_facts, subject_memory_scopes};

use super::facts::{render_recall_documents, AcceptedFacts, RecallBlock, RecallDocument};
use super::policy::ResolvedComposeContextPolicy;

const RECENT_THREAD_LEVEL0_SUMMARY_LIMIT: i64 = 2;
const RECENT_PROJECT_MEMORY_LIMIT: i64 = 3;

pub(crate) struct BuiltContextBlocks {
    pub(crate) blocks: Vec<ComposeContextBlock>,
    pub(crate) summary_count: usize,
    pub(crate) candidate_count_by_pool: BTreeMap<String, usize>,
    pub(crate) dropped_count_by_reason: BTreeMap<String, usize>,
    pub(crate) deduplicated_count: usize,
}

pub(crate) async fn build_context_blocks(
    db: &Db,
    request: &ComposeContextRequest,
    thread: &EngineThread,
    policy: &ResolvedComposeContextPolicy,
    subject_memory_subject_ids: &[String],
    context_project_subject_id: Option<&str>,
    include_preferred: bool,
) -> Result<BuiltContextBlocks, String> {
    let tenant_id = request.tenant_id.as_str();
    let source_id = request.source_id.as_str();
    let (
        (mut candidates, summary_count),
        dream_frontier,
        relevant_candidates,
        mut preferred,
        timeline,
    ) = tokio::try_join!(
        load_frontier_blocks(
            db,
            tenant_id,
            source_id,
            &thread.id,
            context_project_subject_id,
            subject_memory_subject_ids
        ),
        load_dream_frontier_blocks(db, tenant_id, source_id, subject_memory_subject_ids),
        load_relevant_history_blocks(
            db,
            tenant_id,
            source_id,
            thread,
            context_project_subject_id,
            subject_memory_subject_ids,
            request.query_text.as_deref(),
        ),
        async {
            if include_preferred {
                load_user_preferred_blocks(
                    db,
                    tenant_id,
                    source_id,
                    thread,
                    context_project_subject_id,
                )
                .await
            } else {
                Ok(Vec::new())
            }
        },
        super::history::load_requested_timeline(
            db,
            request,
            &thread.id,
            context_project_subject_id
        ),
    )?;
    let subject_start = candidates
        .iter()
        .take_while(|candidate| candidate.block.pool == "thread_continuity")
        .count();
    candidates.splice(subject_start..subject_start, dream_frontier);
    candidates.extend(timeline);
    candidates.extend(relevant_candidates);
    preferred.append(&mut candidates);
    let candidates = preferred;
    let mut candidate_count_by_pool = BTreeMap::new();
    for candidate in &candidates {
        *candidate_count_by_pool
            .entry(candidate.block.pool.clone())
            .or_insert(0) += 1;
    }
    let (blocks, duplicates, budget_drops, duplicate_facts) =
        select_recall_blocks(candidates, policy);
    let mut dropped_count_by_reason = BTreeMap::new();
    if duplicates > 0 {
        dropped_count_by_reason.insert("exact_duplicate".to_string(), duplicates);
    }
    if duplicate_facts > 0 {
        dropped_count_by_reason.insert("repeated_fact".to_string(), duplicate_facts);
    }
    if budget_drops > 0 {
        dropped_count_by_reason.insert("pool_or_total_budget".to_string(), budget_drops);
    }

    Ok(BuiltContextBlocks {
        blocks,
        summary_count,
        candidate_count_by_pool,
        dropped_count_by_reason,
        deduplicated_count: duplicates,
    })
}

async fn load_user_preferred_blocks(
    db: &Db,
    tenant: &str,
    source: &str,
    thread: &EngineThread,
    project: Option<&str>,
) -> Result<Vec<RecallBlock>, String> {
    let Some(agent) = thread_agent_subject_id(thread) else {
        return Ok(Vec::new());
    };
    memory_facts::list_user_preferred(
        db,
        tenant,
        source,
        &thread.id,
        project.unwrap_or("__none__"),
        &agent,
    )
    .await?
    .into_iter()
    .map(|fact| {
        let pool = match fact.scope_kind.as_str() {
            "thread" => "thread_continuity",
            "project" => "project_state",
            _ => "agent_stable_memory",
        };
        let reason = if fact.corrected {
            "user_correction"
        } else {
            "user_pin"
        };
        RecallBlock::from_fact(
            context_block(
                format!("memory-fact:{}", fact.fact_id),
                reason,
                pool,
                (fact.scope_kind != "thread").then(|| fact.scope_key.clone()),
                fact.project_partition_key
                    .clone()
                    .unwrap_or_else(|| "__none__".to_owned()),
                None,
                vec![fact.output_id.clone(), fact.fact_id.clone()],
                fact.searchable_text.clone(),
                reason,
            ),
            &fact,
        )
    })
    .collect()
}

pub(crate) fn count_blocks_by_pool(blocks: &[ComposeContextBlock]) -> BTreeMap<String, usize> {
    let mut counts = BTreeMap::new();
    for block in blocks {
        *counts.entry(block.pool.clone()).or_insert(0) += 1;
    }
    counts
}

pub(crate) fn block_token_count(blocks: &[ComposeContextBlock]) -> usize {
    blocks.iter().map(|block| block.estimated_tokens).sum()
}

fn select_recall_blocks(
    candidates: Vec<RecallBlock>,
    policy: &ResolvedComposeContextPolicy,
) -> (Vec<ComposeContextBlock>, usize, usize, usize) {
    let mut total = 0usize;
    let mut thread = 0usize;
    let mut project = 0usize;
    let mut agent = 0usize;
    let mut relevant = 0usize;
    let mut accepted_facts = AcceptedFacts::default();
    let mut selected = Vec::new();
    let mut duplicates = 0;
    let mut budget_drops = 0;
    let mut duplicate_facts = 0;
    let mut seen_block_ids = std::collections::BTreeSet::new();
    let mut seen_source_frontiers = std::collections::BTreeSet::new();
    let mut seen_content = std::collections::BTreeSet::new();
    for candidate in candidates {
        let (rendered, pending, removed) = candidate.render(&accepted_facts, &mut selected);
        let Some(block) = rendered else {
            duplicates += 1;
            duplicate_facts += removed;
            continue;
        };
        let legacy_key = pending.is_empty().then(|| {
            let mut refs = block.source_refs.clone();
            refs.sort_unstable();
            let text = block
                .text
                .split_whitespace()
                .collect::<Vec<_>>()
                .join(" ")
                .to_lowercase();
            (refs, text)
        });
        if seen_block_ids.contains(&block.block_id)
            || legacy_key.as_ref().is_some_and(|(refs, text)| {
                (!refs.is_empty() && seen_source_frontiers.contains(refs))
                    || seen_content.contains(text)
            })
        {
            duplicates += 1;
            continue;
        }
        let tokens = block.estimated_tokens;
        let pool = if block.pool == "thread_continuity" {
            &mut thread
        } else if block.pool == "project_state" {
            &mut project
        } else if block.pool == "agent_stable_memory" {
            &mut agent
        } else {
            &mut relevant
        };
        let pool_limit = if block.pool == "thread_continuity" {
            policy.max_thread_summary_tokens
        } else if block.pool == "project_state" {
            policy.max_project_memory_tokens
        } else if block.pool == "agent_stable_memory" {
            policy.max_agent_memory_tokens
        } else {
            policy.max_relevant_history_tokens
        };
        if total.saturating_add(tokens) > policy.max_memory_tokens
            || pool.saturating_add(tokens) > pool_limit
        {
            budget_drops += 1;
            continue;
        }
        total = total.saturating_add(tokens);
        *pool = pool.saturating_add(tokens);
        if let Some((refs, normalized_content)) = legacy_key {
            seen_source_frontiers.insert(refs);
            seen_content.insert(normalized_content);
        }
        seen_block_ids.insert(block.block_id.clone());
        accepted_facts.extend(pending, selected.len());
        duplicate_facts += removed;
        selected.push(block);
    }
    (selected, duplicates, budget_drops, duplicate_facts)
}

async fn load_dream_frontier_blocks(
    db: &Db,
    tenant_id: &str,
    source_id: &str,
    subject_ids: &[String],
) -> Result<Vec<RecallBlock>, String> {
    if subject_ids.is_empty() {
        return Ok(Vec::new());
    }
    memory_facts::list_dream_frontier(db, tenant_id, source_id, subject_ids)
        .await?
        .into_iter()
        .map(|fact| {
            let (pool, block_type) = if fact.scope_kind == "project" {
                ("project_state", "project_memory_fact")
            } else {
                ("agent_stable_memory", "agent_memory_fact")
            };
            let block = context_block(
                format!("memory-fact:{}", fact.fact_id),
                block_type,
                pool,
                Some(fact.scope_key.clone()),
                fact.project_partition_key
                    .clone()
                    .unwrap_or_else(|| "__none__".to_owned()),
                None,
                vec![fact.output_id.clone(), fact.fact_id.clone()],
                fact.searchable_text.clone(),
                "published_memory_fact",
            );
            RecallBlock::from_fact(block, &fact)
        })
        .collect()
}

async fn load_relevant_history_blocks(
    db: &Db,
    tenant_id: &str,
    source_id: &str,
    thread: &EngineThread,
    context_project_subject_id: Option<&str>,
    subject_memory_subject_ids: &[String],
    query_text: Option<&str>,
) -> Result<Vec<RecallBlock>, String> {
    let Some(query_text) = query_text.map(str::trim).filter(|value| !value.is_empty()) else {
        return Ok(Vec::new());
    };
    let partition = context_project_subject_id.unwrap_or("__none__");
    let agent_scope_keys = subject_memory_subject_ids
        .iter()
        .filter(|subject| subject.starts_with("agent:"))
        .cloned()
        .collect::<Vec<_>>();
    let facts = memory_facts::search_relevant(
        db,
        tenant_id,
        source_id,
        thread.id.as_str(),
        partition,
        agent_scope_keys.as_slice(),
        query_text,
        100,
    )
    .await?;
    let now = chrono::Utc::now();
    let mut blocks = facts
        .into_iter()
        .map(|fact| {
            let scope_score = match fact.scope_kind.as_str() {
                "thread" => 1.0,
                "project" => 0.9,
                "agent" => 0.7,
                _ => 0.0,
            };
            let age_days = now.signed_duration_since(fact.created_at).num_days().max(0) as f64;
            let recency_score = 1.0 / (1.0 + age_days / 30.0);
            let open_item_score = if fact.searchable_text.starts_with("open_items ") {
                0.25
            } else {
                0.0
            };
            let uncertainty_penalty = if fact.status == "uncertain" { 0.2 } else { 0.0 };
            let user_priority = if fact.pinned || fact.corrected {
                0.8
            } else if fact.deprioritized {
                -0.8
            } else {
                0.0
            };
            let total_score =
                fact.lexical_score * 2.0 + scope_score + recency_score + open_item_score
                    - uncertainty_penalty
                    + user_priority;
            let mut score_components = BTreeMap::new();
            score_components.insert("lexical_match".to_string(), fact.lexical_score);
            score_components.insert("scope_match".to_string(), scope_score);
            score_components.insert("recency".to_string(), recency_score);
            score_components.insert("open_item".to_string(), open_item_score);
            score_components.insert("uncertainty_penalty".to_string(), -uncertainty_penalty);
            score_components.insert("total".to_string(), total_score);
            let mut source_refs = fact.source_refs.clone();
            source_refs.push(fact.output_id.clone());
            source_refs.push(fact.fact_id.clone());
            source_refs.sort();
            source_refs.dedup();
            let project_partition_key = fact
                .project_partition_key
                .clone()
                .unwrap_or_else(|| "__none__".to_string());
            let text = fact.searchable_text.clone();
            RecallBlock::from_fact(
                ComposeContextBlock {
                    block_id: format!("memory-fact:{}", fact.fact_id),
                    block_type: format!("relevant_{}_fact", fact.output_kind),
                    pool: "relevant_history".to_string(),
                    subject_id: (fact.scope_kind != "thread").then(|| fact.scope_key.clone()),
                    project_partition_key,
                    level: None,
                    source_refs,
                    estimated_tokens: super::estimate_tokens(text.as_str()).saturating_add(12),
                    score_components,
                    selection_reason: format!("hybrid_fact_key:{}", fact.fact_key),
                    truncated: false,
                    text,
                },
                &fact,
            )
        })
        .collect::<Result<Vec<_>, String>>()?;
    blocks.sort_by(|left, right| {
        right
            .block
            .score_components
            .get("total")
            .partial_cmp(&left.block.score_components.get("total"))
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| left.block.block_id.cmp(&right.block.block_id))
    });
    Ok(blocks)
}

pub(crate) fn thread_agent_subject_id(thread: &EngineThread) -> Option<String> {
    let subject_id = thread.subject_id.trim();
    let labels = thread.labels.as_ref()?;
    let is_v2 = labels
        .iter()
        .any(|label| label.trim() == "memory-schema:v2");
    let has_matching_agent_label = labels.iter().any(|label| label.trim() == subject_id);
    (is_v2
        && subject_memory_scopes::is_canonical_agent_subject_id(subject_id)
        && has_matching_agent_label)
        .then(|| subject_id.to_string())
}

pub(crate) fn thread_identity_subject_ids(thread: &EngineThread) -> Vec<String> {
    let mut subjects = Vec::new();
    let Some(agent) = thread_agent_subject_id(thread) else {
        return subjects;
    };
    subjects.push(agent);
    for label in thread.labels.as_ref().into_iter().flatten() {
        let label = label.trim();
        if label.starts_with("project:")
            && label.len() > "project:".len()
            && !subjects.iter().any(|value| value == label)
        {
            subjects.push(label.to_string());
        }
    }
    subjects
}

pub(crate) fn thread_allows_dynamic_project_recall(thread: &EngineThread) -> bool {
    thread.labels.as_ref().into_iter().flatten().any(|label| {
        matches!(
            label.trim(),
            "thread-kind:main_chat"
                | "thread-kind:agent_conversation"
                | "thread-kind:story_agent"
                | "thread-kind:approval_agent"
                | "thread-kind:agent_team_run"
        )
    })
}

pub(crate) fn build_thread_summary_level0_text(rows: &[EngineSummary]) -> String {
    let mut ordered = rows.to_vec();
    ordered.sort_by(|left, right| left.created_at.cmp(&right.created_at));
    ordered
        .into_iter()
        .map(|item| item.summary_text)
        .collect::<Vec<_>>()
        .join("\n\n---\n\n")
}

pub(crate) fn build_thread_summary_blocks(
    level0_rows: Vec<EngineSummary>,
    top_summary: Option<EngineSummary>,
) -> (Vec<ComposeContextBlock>, usize) {
    let mut blocks = Vec::new();
    let mut summary_count = level0_rows.len();
    if let Some(top_summary) = top_summary.filter(|summary| summary.level > 0) {
        summary_count += 1;
        let source_ref = top_summary.id.clone();
        blocks.push(context_block(
            source_ref.clone(),
            "thread_summary_top_level",
            "thread_continuity",
            Some(top_summary.subject_id),
            "__none__".to_string(),
            Some(top_summary.level),
            vec![source_ref],
            top_summary.summary_text,
            "highest_thread_summary",
        ));
    }

    if !level0_rows.is_empty() {
        let source_refs = level0_rows
            .iter()
            .map(|summary| summary.id.clone())
            .collect::<Vec<_>>();
        let block_id = format!("thread-summary-level0:{}", source_refs.join(":"));
        let subject_id = level0_rows
            .first()
            .map(|summary| summary.subject_id.clone());
        blocks.push(context_block(
            block_id,
            "thread_summary_level0",
            "thread_continuity",
            subject_id,
            "__none__".to_string(),
            Some(0),
            source_refs,
            build_thread_summary_level0_text(level0_rows.as_slice()),
            "recent_thread_level0",
        ));
    }

    (blocks, summary_count)
}

fn context_block(
    block_id: String,
    block_type: &str,
    pool: &str,
    subject_id: Option<String>,
    project_partition_key: String,
    level: Option<i64>,
    source_refs: Vec<String>,
    text: String,
    selection_reason: &str,
) -> ComposeContextBlock {
    let estimated_tokens = super::estimate_tokens(text.as_str()).saturating_add(12);
    let mut score_components = BTreeMap::new();
    score_components.insert("scope_match".to_string(), 1.0);
    score_components.insert(
        if pool == "thread_continuity" {
            "thread_continuity"
        } else {
            "durable_frontier"
        }
        .to_string(),
        1.0,
    );
    ComposeContextBlock {
        block_id,
        block_type: block_type.to_string(),
        pool: pool.to_string(),
        subject_id,
        project_partition_key,
        level,
        source_refs,
        estimated_tokens,
        score_components,
        selection_reason: selection_reason.to_string(),
        truncated: false,
        text,
    }
}

pub(crate) fn format_subject_memory(item: EngineSubjectMemory) -> String {
    format!(
        "[subject_id={}][memory_type={}][level={}][memory_key={}]\n{}",
        item.subject_id, item.memory_type, item.level, item.memory_key, item.text
    )
}

#[derive(sqlx::FromRow)]
struct FrontierDocument {
    lane: String,
    data: Json<serde_json::Value>,
    visible: bool,
    #[sqlx(flatten)]
    recall: RecallDocument,
}

pub(super) async fn load_frontier_blocks(
    db: &Db,
    tenant_id: &str,
    source_id: &str,
    thread_id: &str,
    context_project_subject_id: Option<&str>,
    subject_ids: &[String],
) -> Result<(Vec<RecallBlock>, usize), String> {
    let partition = context_project_subject_id.unwrap_or("__none__");
    let rows = sqlx::query_as::<_, FrontierDocument>(include_str!("recall_frontier.sql"))
        .bind(tenant_id)
        .bind(source_id)
        .bind(thread_id)
        .bind(partition)
        .bind(RECENT_THREAD_LEVEL0_SUMMARY_LIMIT)
        .bind(subject_ids)
        .bind(subject_memory_scopes::AGENT_STABLE_MEMORY_PROFILE)
        .bind(RECENT_PROJECT_MEMORY_LIMIT)
        .fetch_all(db)
        .await
        .map_err(|error| error.to_string())?;

    let mut level0_rows = Vec::new();
    let mut top_summary = None;
    let mut thread_documents = Vec::new();
    let mut subject_rows = Vec::new();
    let mut subject_documents = Vec::new();
    for row in rows {
        match row.lane.as_str() {
            "thread_recent" | "thread_rollup" => {
                let summary = crate::repositories::postgres::decode(row.data)?;
                if row.lane == "thread_recent" {
                    level0_rows.push(summary);
                } else {
                    top_summary = Some(summary);
                }
                if row.visible {
                    thread_documents.push(row.recall);
                }
            }
            "agent" | "recent" | "rollup" => {
                let memory = crate::repositories::postgres::decode(row.data)?;
                subject_rows.push((row.lane, memory));
                if row.visible {
                    subject_documents.push(row.recall);
                }
            }
            _ => return Err("invalid memory frontier lane".to_owned()),
        }
    }
    let (mut blocks, count) = build_thread_summary_blocks(level0_rows, top_summary);
    for block in &mut blocks {
        block.project_partition_key = partition.to_string();
    }
    let mut frontier = render_recall_documents(blocks, &thread_documents)?;
    frontier.extend(render_recall_documents(
        build_subject_memory_blocks(subject_rows),
        &subject_documents,
    )?);
    Ok((frontier, count))
}

fn build_subject_memory_blocks(
    rows: Vec<(String, EngineSubjectMemory)>,
) -> Vec<ComposeContextBlock> {
    let mut blocks = Vec::new();
    let mut rows = rows.into_iter().peekable();
    while let Some((lane, memory)) = rows.next() {
        let subject = memory.subject_id.clone();
        let block_id = memory.id.clone();
        let level = memory.level;
        if lane == "recent" {
            let mut refs = vec![block_id];
            let mut texts = vec![format_subject_memory(memory)];
            while rows
                .peek()
                .is_some_and(|(lane, memory)| lane == "recent" && memory.subject_id == subject)
            {
                if let Some((_, memory)) = rows.next() {
                    refs.push(memory.id.clone());
                    texts.push(format_subject_memory(memory));
                }
            }
            blocks.push(context_block(
                format!("subject-memory-frontier:{}", refs.join(":")),
                "project_summary_recent",
                "project_state",
                Some(subject.clone()),
                subject,
                Some(level),
                refs,
                texts.join("\n\n---\n\n"),
                "recent_unrolled_subject_frontier",
            ));
            continue;
        }
        let (kind, pool, partition, reason) = if lane == "agent" {
            (
                if level > 0 {
                    "agent_memory_rollup"
                } else {
                    "agent_memory_recent"
                },
                "agent_stable_memory",
                "__none__".to_string(),
                "highest_agent_memory",
            )
        } else {
            (
                "project_summary_rollup",
                "project_state",
                subject.clone(),
                "canonical_subject_frontier",
            )
        };
        blocks.push(context_block(
            block_id.clone(),
            kind,
            pool,
            Some(subject),
            partition,
            Some(level),
            vec![block_id],
            format_subject_memory(memory),
            reason,
        ));
    }

    blocks
}
