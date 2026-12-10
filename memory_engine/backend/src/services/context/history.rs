// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chrono::{DateTime, NaiveDate, Utc};
use futures_util::{stream, StreamExt, TryStreamExt};

use crate::db::Db;
use crate::models::{ComposeContextBlock, ComposeContextRequest};
use crate::repositories::memory_dream_history::{timeline, TimelineScope};
use crate::repositories::memory_facts;

use super::facts::RecallBlock;

pub(super) async fn load_requested_timeline(
    db: &Db,
    request: &ComposeContextRequest,
    thread: &str,
    project: Option<&str>,
) -> Result<Vec<RecallBlock>, String> {
    let Some(query) = request
        .query_text
        .as_deref()
        .filter(|query| asks_about_history(query))
    else {
        return Ok(Vec::new());
    };
    let as_of = requested_time(query);
    let partition = project.unwrap_or("__none__");
    let keys = memory_facts::search_timeline_keys(
        db,
        &request.tenant_id,
        &request.source_id,
        thread,
        partition,
        query,
    )
    .await?;
    let groups = stream::iter(keys)
        .map(|(id, key)| async move {
            timeline(
                db,
                TimelineScope {
                    tenant: &request.tenant_id,
                    source: &request.source_id,
                    id,
                    fact_key: Some(&key),
                    as_of,
                    limit: 4,
                },
            )
            .await
            .map_err(|error| error.to_string())
        })
        .buffered(4)
        .try_collect::<Vec<_>>()
        .await?;
    groups.into_iter().flatten()
        .filter(|row| as_of.is_some() || matches!(row.state.as_str(), "superseded" | "expired"))
        .map(|row| {
            let value = crate::models::structured_payload::render_value(&row.value.0)?;
            let observed = row.observed_at.unwrap_or(row.recorded_at).to_rfc3339();
            let at = as_of.map(|at| format!(" as of {}", at.to_rfc3339())).unwrap_or_default();
            let proof = row.source_refs.iter().take(6).map(String::as_str).collect::<Vec<_>>().join(", ");
            let text = format!("Historical observation{at}\n{} [{}] observed at {observed}: {value}\nEvidence: {proof}", row.fact_key, row.state);
            Ok(RecallBlock::unchanged(ComposeContextBlock {
                block_id: format!("memory-history:{}", row.fact_id),
                block_type: "historical_fact".into(),
                pool: "relevant_history".into(),
                project_partition_key: partition.into(),
                source_refs: row.source_refs,
                estimated_tokens: super::estimate_tokens(&text).saturating_add(12),
                selection_reason: "requested_timeline".into(),
                text,
                ..Default::default()
            }))
        }).collect()
}

fn asks_about_history(query: &str) -> bool {
    if [
        "以前",
        "之前",
        "此前",
        "当时",
        "上个版本",
        "上一个版本",
        "历史",
        "截至",
        "那时",
        "最初",
    ]
    .iter()
    .any(|term| query.contains(term))
    {
        return true;
    }
    let text = query.to_ascii_lowercase();
    [
        "as of ",
        "last version",
        "previous ",
        "earlier ",
        "prior ",
        "before ",
        "historical ",
        "used to ",
        "at the time",
    ]
    .iter()
    .any(|term| text.contains(term))
}

fn requested_time(query: &str) -> Option<DateTime<Utc>> {
    query
        .split(|c: char| c.is_whitespace() || ['，', '。', '？', ',', '?', ')'].contains(&c))
        .find_map(|part| {
            DateTime::parse_from_rfc3339(part)
                .ok()
                .map(|at| at.to_utc())
        })
        .or_else(|| {
            query.as_bytes().windows(10).find_map(|window| {
                let iso = std::str::from_utf8(window).ok()?;
                let date = NaiveDate::parse_from_str(iso, "%Y-%m-%d").ok()?;
                date.and_hms_micro_opt(23, 59, 59, 999_999)
                    .map(|date| date.and_utc())
            })
        })
}
