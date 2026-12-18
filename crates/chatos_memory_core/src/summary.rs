// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chrono::Utc;
use memory_engine_sdk::estimate_text_tokens;
use std::collections::{BTreeMap, BTreeSet};

const IDLE_MS: i64 = 60_000;
const LEASE_MS: i64 = 300_000;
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
}

impl LocalMemory {
    pub(crate) async fn schedule(
        &self,
        c: &mut SqliteConnection,
        key: &str,
        now: bool,
    ) -> Result<()> {
        let due = Utc::now().timestamp_millis() + if now { 0 } else { IDLE_MS };
        sqlx::query("INSERT INTO mem_jobs(ns,scope,due_ms,requested) VALUES(?,?,?,?)
            ON CONFLICT(ns,scope) DO UPDATE SET due_ms=min(due_ms,excluded.due_ms),requested=max(requested,excluded.requested)")
            .bind(&self.ns).bind(key).bind(due).bind(now).execute(c).await?;
        Ok(())
    }
    pub async fn request_summary(&self, scope: &Scope) -> Result<()> {
        let mut tx = self.write.begin_with("BEGIN IMMEDIATE").await?;
        let key = self.register(&mut tx, scope).await?;
        self.schedule(&mut tx, &key, true).await?;
        tx.commit().await?;
        Ok(())
    }

    /// Only the originating device automatically spends its model budget. Inputs are frozen
    /// before leaving SQLite; no transaction is held during generation.
    pub async fn claim(&self, input_tokens: usize) -> Result<Option<Generation>> {
        if input_tokens == 0 {
            return Err(Error::Invalid("input budget"));
        }
        let mut tx = self.write.begin_with("BEGIN IMMEDIATE").await?;
        let now = Utc::now().timestamp_millis();
        let job=sqlx::query_as::<_,(String,String,String,String)>(
            "SELECT scope,thread,agent,project FROM mem_jobs JOIN mem_scopes USING(ns,scope)
             WHERE ns=? AND due_ms<=? AND (until_ms IS NULL OR until_ms<=?) ORDER BY requested DESC,due_ms,scope LIMIT 1")
            .bind(&self.ns).bind(now).bind(now).fetch_optional(&mut *tx).await?;
        let Some((key, thread, agent, project)) = job else {
            return Ok(None);
        };
        let units=sqlx::query_scalar::<_,String>(
            "SELECT unit FROM mem_records r WHERE ns=? AND scope=? AND NOT EXISTS(
               SELECT 1 FROM mem_coverage c WHERE c.ns=r.ns AND c.scope=r.scope AND c.unit=r.unit)
             AND NOT EXISTS (SELECT 1 FROM mem_muted m WHERE (m.ns,m.scope,m.unit)=(r.ns,r.scope,r.unit))
             GROUP BY unit HAVING min(local_origin)=1 AND max(json_extract(payload,'$.role')='user')=1
             AND max(json_extract(payload,'$.role')='assistant')=1
             ORDER BY min(at_us),unit LIMIT ?")
            .bind(&self.ns).bind(&key).bind(MAX_UNITS as i64).fetch_all(&mut *tx).await?;
        let mut input = Vec::new();
        let mut used = 1usize;
        let mut sources = Evidence::new();
        let mut oversized = false;
        for unit in units {
            let rows = sqlx::query_as::<_, (String, String, String, String)>(
                "SELECT id,digest,json_extract(payload,'$.role'),body FROM mem_records
                 WHERE ns=? AND scope=? AND unit=? ORDER BY at_us,id",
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
            if used.saturating_add(cost) > input_tokens {
                if !input.is_empty() {
                    break;
                }
                oversized = true;
                continue;
            }
            used += cost;
            sources.insert(unit, evidence);
            input.extend(turn);
        }
        if input.is_empty() {
            if oversized {
                self.release(&mut tx, &key).await?;
            } else {
                sqlx::query("DELETE FROM mem_jobs WHERE ns=? AND scope=?")
                    .bind(&self.ns)
                    .bind(&key)
                    .execute(&mut *tx)
                    .await?;
            }
            tx.commit().await?;
            return if oversized {
                Err(Error::Invalid("turn exceeds model budget"))
            } else {
                Ok(None)
            };
        }
        let token = uuid::Uuid::new_v4().to_string();
        sqlx::query("UPDATE mem_jobs SET lease=?,until_ms=?,leased_units=?,requested=0 WHERE ns=? AND scope=?")
            .bind(&token)
            .bind(now + LEASE_MS)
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
            token,
        }))
    }

    async fn release(&self, c: &mut SqliteConnection, key: &str) -> Result<()> {
        sqlx::query("UPDATE mem_jobs SET lease=NULL,until_ms=NULL,leased_units=NULL,due_ms=CASE WHEN requested THEN 0 ELSE ? END WHERE ns=? AND scope=?")
            .bind(Utc::now().timestamp_millis()+IDLE_MS).bind(&self.ns).bind(key).execute(c).await?;
        Ok(())
    }
    pub async fn current(&self, g: &Generation) -> Result<bool> {
        if g.ns != self.ns {
            return Ok(false);
        }
        Ok(sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM mem_jobs WHERE ns=? AND scope=? AND lease=? AND until_ms>?)")
            .bind(&self.ns).bind(g.scope.key()?).bind(&g.token).bind(Utc::now().timestamp_millis()).fetch_one(&self.read).await?)
    }

    /// None defers an unavailable local model without storing provider error bodies.
    pub async fn finish(&self, g: Generation, text: Option<String>) -> Result<()> {
        if g.ns != self.ns {
            return Err(Error::Conflict);
        }
        let key = g.scope.key()?;
        let mut tx = self.write.begin_with("BEGIN IMMEDIATE").await?;
        let live:bool=sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM mem_jobs WHERE ns=? AND scope=? AND lease=? AND until_ms>?)")
            .bind(&self.ns).bind(&key).bind(&g.token).bind(Utc::now().timestamp_millis()).fetch_one(&mut *tx).await?;
        if !live {
            return Err(Error::Stale);
        }
        self.release(&mut tx, &key).await?;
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
        c: &mut SqliteConnection,
        key: &str,
        summary: &Summary,
    ) -> Result<bool> {
        for (unit, expected) in &summary.sources {
            let actual = sqlx::query_as::<_, (String, String)>(
                "SELECT id,digest FROM mem_records WHERE ns=? AND scope=? AND unit=?",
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
        c: &mut SqliteConnection,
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
        if sqlx::query("INSERT OR IGNORE INTO mem_summaries(ns,scope,id,payload) VALUES(?,?,?,?)")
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
                USING(ns,scope,unit) WHERE i.ns=? AND i.scope=? AND i.summary_id=? AND i.summary_id<>other.summary_id)")
                .bind(&self.ns).bind(key).bind(&id).fetch_one(&mut *c).await?;
            if overlaps {
                self.rebuild_coverage(c, key).await?;
            } else if self.valid_sources(c, key, s).await? {
                sqlx::query("INSERT INTO mem_coverage(ns,scope,unit,summary_id)
                    SELECT ns,scope,unit,summary_id FROM mem_inputs WHERE ns=? AND scope=? AND summary_id=?")
                    .bind(&self.ns).bind(key).bind(&id).execute(&mut *c).await?;
            }
            self.changed(c, key, "summary", &id, publish).await?;
        }
        Ok(())
    }

    pub(crate) async fn invalidate_unit(
        &self,
        c: &mut SqliteConnection,
        key: &str,
        unit: &str,
    ) -> Result<()> {
        // New, unrelated turns must not cancel a costly request already in flight.
        sqlx::query("UPDATE mem_jobs SET lease=NULL,until_ms=NULL,leased_units=NULL
            WHERE ns=? AND scope=? AND lease IS NOT NULL AND ? IN (SELECT value FROM json_each(leased_units))")
            .bind(&self.ns).bind(key).bind(unit).execute(&mut *c).await?;
        let affected: bool = sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM mem_inputs WHERE ns=? AND scope=? AND unit=?)",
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
                "DELETE FROM mem_summaries WHERE ns=?1 AND scope=?2 AND id IN
                (SELECT summary_id FROM mem_inputs WHERE ns=?1 AND scope=?2 AND unit=?3)",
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
    async fn rebuild_coverage(&self, c: &mut SqliteConnection, key: &str) -> Result<()> {
        let rows = sqlx::query_as::<_, (String, String)>(
            "SELECT id,payload FROM mem_summaries WHERE ns=? AND scope=? ORDER BY id",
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
        sqlx::query("DELETE FROM mem_coverage WHERE ns=? AND scope=?")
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
                sqlx::query("INSERT INTO mem_coverage(ns,scope,unit,summary_id) VALUES(?,?,?,?)")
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
