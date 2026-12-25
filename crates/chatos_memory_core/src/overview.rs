// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[derive(Serialize)]
pub struct MemoryOverview {
    pub enabled: bool,
    pub pending_turns: i64,
    pub queued: bool,
    pub running: bool,
    pub summaries: Vec<String>,
    pub batch_turns: usize,
}

impl LocalMemory {
    pub fn with_summary_enabled(mut self, enabled: bool) -> Self {
        self.summary_enabled = enabled;
        self
    }

    // Earlier workers removed jobs below the model window. Re-enqueue only
    // local, paired private turns. Never reset a lease, retry or manual request.
    pub async fn schedule_direct_backlog(&self) -> Result<()> {
        let batch = chatos_device_policy::bundled()
            .map_err(Error::Invalid)?
            .summary
            .direct_chat_turns;
        sqlx::query("INSERT INTO mem_jobs(ns,scope,due_ms)
            SELECT ns,scope,0 FROM (
                SELECT ns,scope,unit FROM mem_records r JOIN mem_scopes s USING(ns,scope)
                WHERE ns=$1 AND s.thread LIKE 'client-agent:agent:%' AND r.conversation=r.turn
                AND r.payload::json->>'thread_kind'='client_agent'
                AND NOT EXISTS(SELECT FROM mem_coverage c WHERE (c.ns,c.scope,c.unit)=(r.ns,r.scope,r.unit))
                AND NOT EXISTS(SELECT FROM mem_muted m WHERE (m.ns,m.scope,m.unit)=(r.ns,r.scope,r.unit))
                GROUP BY ns,scope,unit HAVING bool_and(local_origin)
                  AND bool_or(payload::json->>'role'='user') AND bool_or(payload::json->>'role'='assistant')
            ) paired GROUP BY ns,scope HAVING count(*) >= $2
            ON CONFLICT DO NOTHING").bind(&self.ns).bind(batch as i64).execute(&self.write).await?;
        Ok(())
    }

    pub async fn overview(&self, scope: &Scope) -> Result<MemoryOverview> {
        let key = scope.key()?;
        let mut tx = self
            .read
            .begin_with("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
            .await?;
        let pending_turns: i64 = sqlx::query_scalar("SELECT count(*) FROM (
            SELECT unit FROM mem_records r WHERE ns=$1 AND scope=$2
              AND conversation=turn AND payload::json->>'thread_kind'='client_agent'
              AND NOT EXISTS (SELECT FROM mem_coverage c WHERE (c.ns,c.scope,c.unit)=(r.ns,r.scope,r.unit))
              AND NOT EXISTS (SELECT FROM mem_muted m WHERE (m.ns,m.scope,m.unit)=(r.ns,r.scope,r.unit))
            GROUP BY unit HAVING bool_and(local_origin) AND bool_or(payload::json->>'role'='user')
              AND bool_or(payload::json->>'role'='assistant')) pairs")
            .bind(&self.ns).bind(&key).fetch_one(&mut *tx).await?;
        let job: Option<(bool, bool)> = sqlx::query_as(
            "SELECT coalesce(until_ms > $3,false), requested FROM mem_jobs WHERE ns=$1 AND scope=$2",
        )
        .bind(&self.ns)
        .bind(&key)
        .bind(chrono::Utc::now().timestamp_millis())
        .fetch_optional(&mut *tx)
        .await?;
        // Only display active summaries. Corrections/forget operations mute
        // the source material, just as they do in compose.
        let summaries = sqlx::query_scalar::<_, String>(
            "SELECT left(s.payload::json->>'text',4000) FROM mem_summaries s
             JOIN mem_coverage c ON (s.ns,s.scope,s.id)=(c.ns,c.scope,c.summary_id)
             JOIN mem_records r ON (c.ns,c.scope,c.unit)=(r.ns,r.scope,r.unit)
             WHERE s.ns=$1 AND s.scope=$2 AND NOT EXISTS(
                 SELECT FROM mem_muted m JOIN mem_inputs i USING(ns,scope,unit)
                 WHERE (i.ns,i.scope,i.summary_id)=(s.ns,s.scope,s.id))
             GROUP BY s.ns,s.scope,s.id ORDER BY max(r.at_us) DESC,s.id LIMIT 10",
        )
        .bind(&self.ns)
        .bind(&key)
        .fetch_all(&mut *tx)
        .await?;
        tx.commit().await?;
        let batch_turns = chatos_device_policy::bundled()
            .map_err(Error::Invalid)?
            .summary
            .direct_chat_turns;
        Ok(MemoryOverview {
            enabled: self.summary_enabled,
            pending_turns,
            queued: pending_turns > 0
                && job.is_some_and(|(live, requested)| {
                    live || requested || pending_turns >= batch_turns as i64
                }),
            running: job.is_some_and(|(live, _)| live),
            summaries,
            batch_turns,
        })
    }
}
