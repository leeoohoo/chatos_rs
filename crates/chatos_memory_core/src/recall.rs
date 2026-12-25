// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use crate::summary::Summary;
use memory_engine_sdk::{
    estimate_text_tokens, ComposeContextBlock, ComposeContextMeta, ComposeContextPolicy,
    ComposeContextResponse, ComposeTokenBudget, CONSERVATIVE_TOKEN_ESTIMATOR_ID,
};

impl LocalMemory {
    /// Return the newest complete suffix within the raw budget. A current turn can never
    /// re-enter the request through either raw history or a derived block.
    pub async fn compose(
        &self,
        scope: &Scope,
        current: Option<&str>,
        revision: &str,
        policy: &ComposeContextPolicy,
    ) -> Result<ComposeContextResponse> {
        let key = scope.key()?;
        checked(revision)?;
        if policy.max_memory_tokens == 0 {
            return Err(Error::Invalid("budget"));
        }
        let mut tx = self
            .read
            .begin_with("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
            .await?;
        let epoch: i64 = sqlx::query_scalar("SELECT epoch FROM mem_accounts WHERE ns=$1")
            .bind(&self.ns)
            .fetch_one(&mut *tx)
            .await?;
        let mut blocks = Vec::new();
        let mut recent = Vec::new();
        let mut used = ComposeTokenBudget::default();
        let requested = ComposeTokenBudget {
            total: policy.max_memory_tokens,
            recent_records: policy.max_recent_record_tokens,
            thread_continuity: policy.max_thread_summary_tokens,
            project_state: policy.max_project_memory_tokens,
            agent_stable_memory: policy.max_agent_memory_tokens,
            relevant_history: 0,
        };
        let mut meta = ComposeContextMeta {
            policy_revision: "local-memory-v1".into(),
            model_capability_revision: revision.into(),
            budget_requested: requested.clone(),
            budget_effective: requested.clone(),
            estimator_id: CONSERVATIVE_TOKEN_ESTIMATOR_ID.into(),
            recall_epoch: Some(epoch),
            project_context_verified: true,
            ..Default::default()
        };
        let units = sqlx::query_scalar::<_, String>(
            concat!("SELECT r.unit FROM mem_records r LEFT JOIN mem_coverage c USING(ns,scope,unit)
             WHERE r.ns=$1 AND r.scope=$2 AND c.unit IS NULL
             AND NOT EXISTS (SELECT 1 FROM mem_muted m WHERE (m.ns,m.scope,m.unit)=(r.ns,r.scope,r.unit))
             AND ($3 IS NULL OR r.turn<>$4)
             GROUP BY r.unit HAVING NOT bool_or(",legacy_wake!(),") ORDER BY max(r.at_us) DESC,r.unit DESC LIMIT $5"),
        )
        .bind(&self.ns)
        .bind(&key)
        .bind(current)
        .bind(current)
        .bind(
            i64::try_from(requested.recent_records.min(requested.total) / 12 + 1)
                .unwrap_or(i64::MAX),
        )
        .fetch_all(&mut *tx)
        .await?;
        meta.candidate_count_by_pool
            .insert("raw_tail".into(), units.len());
        for unit in units {
            let records=sqlx::query_scalar::<_,String>(
                "SELECT payload FROM mem_records WHERE ns=$1 AND scope=$2 AND unit=$3 ORDER BY at_us DESC,id DESC")
                .bind(&self.ns).bind(&key).bind(unit).fetch_all(&mut *tx).await?;
            let records = records
                .iter()
                .map(|r| serde_json::from_str::<Message>(r))
                .collect::<std::result::Result<Vec<_>, _>>()?;
            let cost = records
                .iter()
                .map(|r| estimate_text_tokens(&r.text) + 12)
                .sum::<usize>();
            if cost
                > requested
                    .recent_records
                    .min(requested.total)
                    .saturating_sub(used.recent_records)
            {
                meta.needs_compaction = true;
                meta.dropped_count_by_reason
                    .insert("raw_tail_budget".into(), records.len());
                break;
            }
            used.recent_records += cost;
            recent.extend(records.into_iter().map(|r| r.into_record(self, scope)));
        }
        recent.reverse();
        meta.oldest_pending_record_at = recent.first().map(|r| r.created_at.clone());
        used.total = used.recent_records;
        let mut redundant = std::collections::BTreeSet::new();
        let mut selected = std::collections::BTreeSet::new();
        for v in self.dream(&mut tx, scope, current).await? {
            use memory_engine_sdk::MemoryReviewScope as Layer;
            let fact = v.fact;
            redundant.extend(fact.replaces);
            redundant.extend(fact.equivalent_to);
            redundant.extend(fact.conflicts_with.iter().cloned());
            if v.current || (!fact.conflicts_with.is_empty() && !fact.corrected) {
                redundant.insert(v.summary_id);
                continue;
            }
            let (pool, limit, spent, subject) = match v.layer {
                Layer::Thread => (
                    "thread_continuity",
                    requested.thread_continuity,
                    &mut used.thread_continuity,
                    format!("agent:{}", scope.agent),
                ),
                Layer::Project => (
                    "project_state",
                    requested.project_state,
                    &mut used.project_state,
                    scope.project.clone(),
                ),
                Layer::Agent => (
                    "agent_stable_memory",
                    requested.agent_stable_memory,
                    &mut used.agent_stable_memory,
                    format!("agent:{}", scope.agent),
                ),
            };
            *meta.candidate_count_by_pool.entry(pool.into()).or_default() += 1;
            let text = format!(
                "{}: {}",
                fact.fact_key,
                fact.value.as_str().unwrap_or_default()
            );
            let tokens = estimate_text_tokens(&text) + 24;
            if tokens > limit.saturating_sub(*spent)
                || tokens > requested.total.saturating_sub(used.total)
            {
                *meta
                    .dropped_count_by_reason
                    .entry(format!("{pool}_budget"))
                    .or_default() += 1;
                continue;
            }
            if !selected.insert(text.clone()) {
                meta.deduplicated_count += 1;
                continue;
            }
            used.total += tokens;
            *spent += tokens;
            blocks.push(ComposeContextBlock {
                block_id: fact.fact_id,
                block_type: format!("{}_memory_fact", dream::layer(v.layer)),
                pool: pool.into(),
                subject_id: Some(subject),
                project_partition_key: scope.project.clone(),
                level: Some(1),
                source_refs: fact.source_refs,
                estimated_tokens: tokens,
                selection_reason: if fact.pinned { "pinned" } else { "local_dream" }.into(),
                text,
                ..Default::default()
            });
        }
        let fact_count = blocks.len();
        let summaries=sqlx::query_as::<_,(String,String)>(
            "SELECT s.id,s.payload FROM mem_summaries s JOIN mem_coverage c ON
              (c.ns,c.scope,c.summary_id)=(s.ns,s.scope,s.id) JOIN mem_records r ON (r.ns,r.scope,r.unit)=(c.ns,c.scope,c.unit)
             WHERE s.ns=$1 AND s.scope=$2
             AND NOT EXISTS (SELECT 1 FROM mem_muted m JOIN mem_inputs i USING(ns,scope,unit)
                WHERE (i.ns,i.scope,i.summary_id)=(s.ns,s.scope,s.id))
             GROUP BY s.ns,s.scope,s.id HAVING ($3 IS NULL OR NOT bool_or(r.turn=$4))
             ORDER BY max(r.at_us) DESC,s.id LIMIT $5")
            .bind(&self.ns).bind(&key).bind(current).bind(current)
            .bind(i64::try_from(requested.thread_continuity.min(requested.total)/12+1).unwrap_or(i64::MAX))
            .fetch_all(&mut *tx).await?;
        meta.candidate_count_by_pool
            .entry("thread_continuity".into())
            .and_modify(|n| *n += summaries.len())
            .or_insert(summaries.len());
        for (id, payload) in summaries {
            if redundant.contains(&id) {
                continue;
            }
            let s: Summary = serde_json::from_str(&payload)?;
            let tokens = estimate_text_tokens(&s.text) + 24;
            if tokens
                > requested
                    .thread_continuity
                    .saturating_sub(used.thread_continuity)
                || tokens > requested.total.saturating_sub(used.total)
            {
                *meta
                    .dropped_count_by_reason
                    .entry("thread_budget".into())
                    .or_default() += 1;
                continue;
            }
            used.thread_continuity += tokens;
            used.total += tokens;
            blocks.push(ComposeContextBlock {
                block_id: id,
                block_type: "thread_summary".into(),
                pool: "thread_continuity".into(),
                subject_id: Some(format!("agent:{}", scope.agent)),
                project_partition_key: scope.project.clone(),
                level: Some(0),
                source_refs: s
                    .sources
                    .into_values()
                    .flat_map(|r| r.into_keys())
                    .collect(),
                estimated_tokens: tokens,
                selection_reason: "local_thread_summary".into(),
                text: s.text,
                ..Default::default()
            });
        }
        tx.commit().await?;
        if self.epoch().await? != epoch {
            return Err(Error::Stale);
        }
        blocks[fact_count..].reverse();
        meta.summary_count = blocks.len() - fact_count;
        meta.recent_record_count = recent.len();
        meta.selected_count_by_pool
            .insert("raw_tail".into(), recent.len());
        for block in &blocks {
            *meta
                .selected_count_by_pool
                .entry(block.pool.clone())
                .or_default() += 1;
        }
        meta.budget_used = used;
        Ok(ComposeContextResponse {
            thread_id: scope.thread.clone(),
            blocks,
            recent_records: recent,
            meta,
        })
    }
}
