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
        let mut tx = self.read.begin().await?;
        let epoch: i64 = sqlx::query_scalar("SELECT epoch FROM mem_accounts WHERE ns=?")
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
            "SELECT r.unit FROM mem_records r LEFT JOIN mem_coverage c USING(ns,scope,unit)
             WHERE r.ns=? AND r.scope=? AND c.unit IS NULL AND (? IS NULL OR r.turn<>?)
             GROUP BY r.unit ORDER BY max(r.at_us) DESC,r.unit DESC LIMIT ?",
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
                "SELECT payload FROM mem_records WHERE ns=? AND scope=? AND unit=? ORDER BY at_us DESC,id DESC")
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
        let summaries=sqlx::query_as::<_,(String,String)>(
            "SELECT s.id,s.payload FROM mem_summaries s JOIN mem_coverage c ON
              (c.ns,c.scope,c.summary_id)=(s.ns,s.scope,s.id) JOIN mem_records r USING(ns,scope,unit)
             WHERE s.ns=? AND s.scope=? GROUP BY s.id HAVING (? IS NULL OR max(r.turn=?)=0)
             ORDER BY max(r.at_us) DESC,s.id LIMIT ?")
            .bind(&self.ns).bind(&key).bind(current).bind(current)
            .bind(i64::try_from(requested.thread_continuity.min(requested.total)/12+1).unwrap_or(i64::MAX))
            .fetch_all(&mut *tx).await?;
        meta.candidate_count_by_pool
            .insert("thread_continuity".into(), summaries.len());
        for (id, payload) in summaries {
            let s: Summary = serde_json::from_str(&payload)?;
            let tokens = estimate_text_tokens(&s.text) + 24;
            if tokens
                > requested
                    .thread_continuity
                    .saturating_sub(used.thread_continuity)
                || tokens
                    > requested
                        .total
                        .saturating_sub(used.recent_records + used.thread_continuity)
            {
                *meta
                    .dropped_count_by_reason
                    .entry("thread_budget".into())
                    .or_default() += 1;
                continue;
            }
            used.thread_continuity += tokens;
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
        blocks.reverse();
        meta.summary_count = blocks.len();
        meta.recent_record_count = recent.len();
        meta.selected_count_by_pool
            .insert("raw_tail".into(), recent.len());
        meta.selected_count_by_pool
            .insert("thread_continuity".into(), blocks.len());
        used.total = used.thread_continuity + used.recent_records;
        meta.budget_used = used;
        Ok(ComposeContextResponse {
            thread_id: scope.thread.clone(),
            blocks,
            recent_records: recent,
            meta,
        })
    }
}
