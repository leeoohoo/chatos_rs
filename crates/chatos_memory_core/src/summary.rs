// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chrono::Utc;
use memory_engine_sdk::{estimate_text_tokens, estimate_utf8_bytes_tokens};
use std::collections::{BTreeMap, BTreeSet};

fn policy() -> Result<&'static chatos_device_policy::SummaryPolicy> {
    Ok(&chatos_device_policy::bundled()
        .map_err(Error::Invalid)?
        .summary)
}

// Sync compatibility limit remains fixed even if a device generates smaller batches.
const MAX_UNITS: usize = 64;

type Evidence = BTreeMap<String, BTreeMap<String, String>>;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Summary {
    pub sources: Evidence,
    pub text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub facts: Vec<dream::Observation>,
}

#[derive(Serialize)]
pub struct SummaryInput {
    pub role: String,
    pub text: String,
}

/// A one-shot lease. Only deliberately selected conversation text may become model input.
pub struct Generation {
    pub scope: Scope,
    pub input: Vec<SummaryInput>,
    ns: String,
    sources: Evidence,
    token: String,
    forced: bool,
    // Input order can differ from BTreeMap order. Each offset ends a full turn.
    turns: Vec<(String, usize)>,
}

impl Generation {
    /// Retry a provider-rejected payload using only its older half. Keep
    /// coverage in lockstep with the actual text; the rest stays unsummarized.
    pub fn reduce_after_context_rejection(&mut self) -> bool {
        let keep = self.turns.len() / 2;
        if keep == 0 {
            return false;
        }
        for (unit, _) in self.turns.drain(keep..) {
            self.sources.remove(&unit);
        }
        self.input.truncate(self.turns[keep - 1].1);
        true
    }
}

impl LocalMemory {
    pub(crate) async fn schedule(&self, c: &mut PgConnection, key: &str, now: bool) -> Result<()> {
        let due = Utc::now().timestamp_millis() + if now { 0 } else { policy()?.schedule_delay_ms };
        sqlx::query("INSERT INTO mem_jobs(ns,scope,due_ms,requested) VALUES($1,$2,$3,$4)
            ON CONFLICT(ns,scope) DO UPDATE SET due_ms=least(mem_jobs.due_ms,excluded.due_ms),requested=mem_jobs.requested OR excluded.requested")
            .bind(&self.ns).bind(key).bind(due).bind(now).execute(c).await?;
        Ok(())
    }
    pub async fn request_summary(&self, scope: &Scope) -> Result<()> {
        let mut tx = self.write.begin().await?;
        let key = self.register(&mut tx, scope).await?;
        self.schedule(&mut tx, &key, true).await?;
        tx.commit().await?;
        Ok(())
    }

    /// Only the originating device automatically spends its model budget. Inputs are frozen
    /// before leaving PostgreSQL; no transaction is held during generation.
    pub async fn claim(&self, input_tokens: usize) -> Result<Option<Generation>> {
        self.claim_for_model(input_tokens, input_tokens).await
    }

    /// The trigger uses reported capacity. The smaller payload budget
    /// already excludes the system prompt. Never compare the
    /// threshold to a single batch: 64 short turns may fill only part of a window.
    pub async fn claim_for_model(
        &self,
        input_capacity: usize,
        input_tokens: usize,
    ) -> Result<Option<Generation>> {
        if input_tokens == 0 || input_tokens > input_capacity {
            return Err(Error::Invalid("input budget"));
        }
        self.claim_batch(Some((input_capacity, input_tokens))).await
    }

    /// With no advertised window, don't guess a token threshold. Process a
    /// complete sync batch, or a shorter one when explicitly requested.
    pub async fn claim_without_window(&self) -> Result<Option<Generation>> {
        self.claim_batch(None).await
    }

    async fn claim_batch(&self, limits: Option<(usize, usize)>) -> Result<Option<Generation>> {
        let policy = policy()?;
        let mut tx = self.write.begin().await?;
        let now = Utc::now().timestamp_millis();
        let job = sqlx::query_as::<_, (String, String, String, String, bool)>(
            "SELECT scope,thread,agent,project,requested OR lease IS NOT NULL
             FROM mem_jobs JOIN mem_scopes USING(ns,scope)
             WHERE ns=$1 AND due_ms<=$2 AND (until_ms IS NULL OR until_ms<=$3)
             ORDER BY requested DESC,due_ms,scope LIMIT 1",
        )
        .bind(&self.ns)
        .bind(now)
        .bind(now)
        .fetch_optional(&mut *tx)
        .await?;
        let Some((key, thread, agent, project, forced)) = job else {
            return Ok(None);
        };
        // Match the serialized SummaryInput array, counting one separator per
        // message and one extra byte for the two brackets less the last separator.
        // The window aggregate runs before LIMIT and returns no extra text.
        let units = sqlx::query_as::<_, (String, i64, i64)>(
            concat!("WITH eligible AS (
               SELECT unit, min(at_us) AS first_at,
                      bool_and(conversation=turn AND payload::json->>'thread_kind'='client_agent') AS direct,
                      sum(octet_length(to_json(body)::text) + octet_length(to_json(payload::json->>'role')::text) + 18) AS bytes
               FROM mem_records r WHERE ns=$1 AND scope=$2 AND NOT EXISTS(
                 SELECT 1 FROM mem_coverage c WHERE c.ns=r.ns AND c.scope=r.scope AND c.unit=r.unit)
               AND NOT EXISTS (SELECT 1 FROM mem_muted m WHERE (m.ns,m.scope,m.unit)=(r.ns,r.scope,r.unit))
               GROUP BY unit HAVING bool_and(local_origin) AND bool_or((payload::json->>'role')='user')
               AND bool_or((payload::json->>'role')='assistant') AND NOT bool_or(",legacy_wake!(),")
             )
             SELECT unit, (1+sum(bytes) OVER ())::bigint, count(*) FILTER (WHERE direct) OVER ()
             FROM eligible ORDER BY first_at,unit LIMIT $3"))
            .bind(&self.ns).bind(&key).bind(policy.max_turns as i64).fetch_all(&mut *tx).await?;
        let pending = units.first().map_or(0, |(_, bytes, _)| {
            estimate_utf8_bytes_tokens(usize::try_from(*bytes).unwrap_or(usize::MAX))
        });
        let direct_batch = thread.starts_with("client-agent:agent:")
            && units
                .first()
                .is_some_and(|(_, _, count)| *count >= policy.direct_chat_turns as i64);
        let ready = direct_batch
            || match limits {
                Some((capacity, _)) => {
                    pending >= policy.automatic_threshold_tokens.resolve(capacity)
                }
                None => units.len() == policy.max_turns,
            };
        if units.is_empty() || (!forced && !ready) {
            // A new local message or explicit compaction will enqueue the scope again.
            sqlx::query("DELETE FROM mem_jobs WHERE ns=$1 AND scope=$2")
                .bind(&self.ns)
                .bind(&key)
                .execute(&mut *tx)
                .await?;
            tx.commit().await?;
            return Ok(None);
        }
        let mut input = Vec::new();
        let mut used = 1usize;
        let mut sources = Evidence::new();
        let mut turns = Vec::new();
        for (unit, _, _) in units {
            let rows = sqlx::query_as::<_, (String, String, String, String)>(
                "SELECT id,digest,(payload::json->>'role'),body FROM mem_records
                 WHERE ns=$1 AND scope=$2 AND unit=$3 ORDER BY at_us,id",
            )
            .bind(&self.ns)
            .bind(&key)
            .bind(&unit)
            .fetch_all(&mut *tx)
            .await?;
            let mut evidence = BTreeMap::new();
            let mut turn = Vec::new();
            for (id, digest, role, text) in rows {
                evidence.insert(id, digest);
                turn.push(SummaryInput { role, text });
            }
            let cost = estimate_text_tokens(&serde_json::to_string(&turn)?) + 1;
            if limits.is_some_and(|(_, budget)| used.saturating_add(cost) > budget) {
                if !input.is_empty() {
                    break;
                }
                continue;
            }
            used += cost;
            input.extend(turn);
            turns.push((unit.clone(), input.len()));
            sources.insert(unit, evidence);
        }
        if input.is_empty() {
            self.release(&mut tx, &key, policy.retry_delay_ms, forced)
                .await?;
            tx.commit().await?;
            return Err(Error::Invalid("turn exceeds model budget"));
        }
        let token = uuid::Uuid::new_v4().to_string();
        sqlx::query("UPDATE mem_jobs SET lease=$1,until_ms=$2,leased_units=$3,requested=false WHERE ns=$4 AND scope=$5")
            .bind(&token)
            .bind(now + policy.lease_ms)
            .bind(serde_json::to_string(&sources.keys().collect::<Vec<_>>())?)
            .bind(&self.ns)
            .bind(&key)
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
        Ok(Some(Generation {
            scope: Scope {
                thread,
                agent,
                project,
            },
            ns: self.ns.clone(),
            input,
            sources,
            turns,
            token,
            forced,
        }))
    }

    async fn release(
        &self,
        c: &mut PgConnection,
        key: &str,
        delay_ms: i64,
        retry_forced: bool,
    ) -> Result<()> {
        sqlx::query("UPDATE mem_jobs SET lease=NULL,until_ms=NULL,leased_units=NULL,due_ms=CASE WHEN requested AND lease IS NOT NULL THEN 0 ELSE $1 END, requested=requested OR $2 WHERE ns=$3 AND scope=$4")
            .bind(Utc::now().timestamp_millis()+delay_ms).bind(retry_forced).bind(&self.ns).bind(key).execute(c).await?;
        Ok(())
    }
    pub async fn current(&self, g: &Generation) -> Result<bool> {
        if g.ns != self.ns {
            return Ok(false);
        }
        Ok(sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM mem_jobs WHERE ns=$1 AND scope=$2 AND lease=$3 AND until_ms>$4)")
            .bind(&self.ns).bind(g.scope.key()?).bind(&g.token).bind(Utc::now().timestamp_millis()).fetch_one(&self.read).await?)
    }

    /// None defers an unavailable local model without storing provider error bodies.
    pub async fn finish(&self, g: Generation, text: Option<String>) -> Result<()> {
        if g.ns != self.ns {
            return Err(Error::Conflict);
        }
        let key = g.scope.key()?;
        let mut tx = self.write.begin().await?;
        let live:bool=sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM mem_jobs WHERE ns=$1 AND scope=$2 AND lease=$3 AND until_ms>$4)")
            .bind(&self.ns).bind(&key).bind(&g.token).bind(Utc::now().timestamp_millis()).fetch_one(&mut *tx).await?;
        if !live {
            return Err(Error::Stale);
        }
        let delay_ms = if text.is_some() {
            policy()?.schedule_delay_ms
        } else {
            policy()?.retry_delay_ms
        };
        self.release(&mut tx, &key, delay_ms, g.forced && text.is_none())
            .await?;
        if let Some(text) = text {
            let (text, facts) = dream::extract(text, &g.scope);
            let summary = Summary {
                facts,
                sources: g.sources,
                text,
            };
            if !self.valid_sources(&mut tx, &key, &summary).await? {
                return Err(Error::Stale);
            }
            self.add_summary(&mut tx, &key, &summary, true).await?;
        }
        tx.commit().await?;
        Ok(())
    }

    pub(crate) async fn valid_sources(
        &self,
        c: &mut PgConnection,
        key: &str,
        summary: &Summary,
    ) -> Result<bool> {
        for (unit, expected) in &summary.sources {
            let actual = sqlx::query_as::<_, (String, String)>(
                "SELECT id,digest FROM mem_records WHERE ns=$1 AND scope=$2 AND unit=$3",
            )
            .bind(&self.ns)
            .bind(key)
            .bind(unit)
            .fetch_all(&mut *c)
            .await?;
            if actual.is_empty()
                || actual.len() != expected.len()
                || actual.iter().any(|(id, d)| expected.get(id) != Some(d))
            {
                return Ok(false);
            }
        }
        Ok(true)
    }

    pub(crate) async fn add_summary(
        &self,
        c: &mut PgConnection,
        key: &str,
        s: &Summary,
        publish: bool,
    ) -> Result<()> {
        if s.sources.is_empty()
            || s.sources.len() > MAX_UNITS
            || s.text.trim().is_empty()
            || s.text.len() > 262144
        {
            return Err(Error::Invalid("summary"));
        }
        for unit in s.sources.keys() {
            if self.is_forgotten(c, key, unit).await? {
                return Ok(());
            }
        }
        let id = hash(s)?;
        if sqlx::query("INSERT INTO mem_summaries(ns,scope,id,payload) VALUES($1,$2,$3,$4) ON CONFLICT DO NOTHING")
            .bind(&self.ns)
            .bind(key)
            .bind(&id)
            .bind(serde_json::to_string(s)?)
            .execute(&mut *c)
            .await?
            .rows_affected()
            > 0
        {
            self.index_facts(c, key, &id, &s.facts).await?;
            let overlaps:bool=sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM mem_inputs i JOIN mem_inputs other
                USING(ns,scope,unit) WHERE i.ns=$1 AND i.scope=$2 AND i.summary_id=$3 AND i.summary_id<>other.summary_id)")
                .bind(&self.ns).bind(key).bind(&id).fetch_one(&mut *c).await?;
            if overlaps {
                self.rebuild_coverage(c, key).await?;
            } else if self.valid_sources(c, key, s).await? {
                sqlx::query("INSERT INTO mem_coverage(ns,scope,unit,summary_id)
                    SELECT ns,scope,unit,summary_id FROM mem_inputs WHERE ns=$1 AND scope=$2 AND summary_id=$3")
                    .bind(&self.ns).bind(key).bind(&id).execute(&mut *c).await?;
            }
            self.changed(c, key, "summary", &id, publish).await?;
        }
        Ok(())
    }

    pub(crate) async fn invalidate_unit(
        &self,
        c: &mut PgConnection,
        key: &str,
        unit: &str,
    ) -> Result<()> {
        // New, unrelated turns must not cancel a costly request already in flight.
        sqlx::query("UPDATE mem_jobs SET lease=NULL,until_ms=NULL,leased_units=NULL
            WHERE ns=$1 AND scope=$2 AND lease IS NOT NULL AND $3 IN (SELECT value FROM json_array_elements_text(leased_units::json))")
            .bind(&self.ns).bind(key).bind(unit).execute(&mut *c).await?;
        let affected: bool = sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM mem_inputs WHERE ns=$1 AND scope=$2 AND unit=$3)",
        )
        .bind(&self.ns)
        .bind(key)
        .bind(unit)
        .fetch_one(&mut *c)
        .await?;
        if !affected {
            return Ok(());
        }
        if self.is_forgotten(c, key, unit).await? {
            sqlx::query(
                "DELETE FROM mem_summaries WHERE ns=$1 AND scope=$2 AND id IN
                (SELECT summary_id FROM mem_inputs WHERE ns=$1 AND scope=$2 AND unit=$3)",
            )
            .bind(&self.ns)
            .bind(key)
            .bind(unit)
            .execute(&mut *c)
            .await?;
        }
        self.rebuild_coverage(c, key).await?;
        self.schedule(c, key, false).await
    }

    /// Compute the same active cover after out-of-order delivery or overlapping offline jobs.
    async fn rebuild_coverage(&self, c: &mut PgConnection, key: &str) -> Result<()> {
        let rows = sqlx::query_as::<_, (String, String)>(
            "SELECT id,payload FROM mem_summaries WHERE ns=$1 AND scope=$2 ORDER BY id",
        )
        .bind(&self.ns)
        .bind(key)
        .fetch_all(&mut *c)
        .await?;
        let mut candidates = rows
            .into_iter()
            .map(|(id, p)| Ok((id, serde_json::from_str::<Summary>(&p)?)))
            .collect::<Result<Vec<_>>>()?;
        candidates.sort_by_key(|(_, s)| std::cmp::Reverse(s.sources.len()));
        sqlx::query("DELETE FROM mem_coverage WHERE ns=$1 AND scope=$2")
            .bind(&self.ns)
            .bind(key)
            .execute(&mut *c)
            .await?;
        let mut used = BTreeSet::new();
        for (id, s) in candidates {
            if s.sources.keys().any(|k| used.contains(k)) || !self.valid_sources(c, key, &s).await?
            {
                continue;
            }
            for unit in s.sources.into_keys() {
                sqlx::query(
                    "INSERT INTO mem_coverage(ns,scope,unit,summary_id) VALUES($1,$2,$3,$4)",
                )
                .bind(&self.ns)
                .bind(key)
                .bind(&unit)
                .bind(&id)
                .execute(&mut *c)
                .await?;
                used.insert(unit);
            }
        }
        Ok(())
    }
}
