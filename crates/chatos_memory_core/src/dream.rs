// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Dream is a deterministic reduction of observations extracted during summarization.
//! No second provider request, clock-based last-writer wins or cross-project promotion.
use super::*;
use chrono::Utc;
use memory_engine_sdk::{
    MemoryReviewAction as Action, MemoryReviewFact as Fact, MemoryReviewReceipt as Receipt,
    MemoryReviewScope as Layer,
};
use std::collections::BTreeMap;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Observation {
    scope: Layer,
    key: String,
    value: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    expires_at: Option<String>,
}
impl Observation {
    fn valid(&self) -> bool {
        checked(&self.key).is_ok()
            && self.key.len() <= 160
            && !self.value.trim().is_empty()
            && self.value.len() <= 2048
            && self
                .expires_at
                .as_ref()
                .is_none_or(|v| DateTime::parse_from_rfc3339(v).is_ok())
    }
}

pub(crate) fn extract(text: String, scope: &Scope) -> (String, Vec<Observation>) {
    let raw = text
        .trim()
        .trim_start_matches("```json")
        .trim_matches('`')
        .trim();
    let Ok(doc) = serde_json::from_str::<Value>(raw) else {
        return (text, vec![]);
    };
    let Some(summary) = doc["summary"].as_str().filter(|s| !s.trim().is_empty()) else {
        return (text, vec![]);
    };
    let mut facts = BTreeMap::new();
    for v in doc["facts"].as_array().into_iter().flatten().take(16) {
        let Ok(mut observation) = serde_json::from_value::<Observation>(v.clone()) else {
            continue;
        };
        observation.key = observation.key.trim().to_lowercase();
        if !observation.valid() {
            continue;
        }
        if scope.project == "__none__" && observation.scope == Layer::Project {
            observation.scope = Layer::Thread;
        }
        facts.insert(
            (layer(observation.scope), observation.key.clone()),
            observation,
        );
    }
    (summary.trim().into(), facts.into_values().collect())
}

pub(crate) fn layer(kind: Layer) -> &'static str {
    match kind {
        Layer::Thread => "thread",
        Layer::Project => "project",
        Layer::Agent => "agent",
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Edit {
    operation_id: String,
    revision: i64,
    fact_id: String,
    action: Action,
}

pub(crate) struct Candidate {
    pub layer: Layer,
    pub fact: Fact,
    pub summary_id: String,
    pub current: bool,
}

impl LocalMemory {
    pub(crate) async fn index_facts(
        &self,
        c: &mut SqliteConnection,
        scope: &str,
        id: &str,
        observations: &[Observation],
    ) -> Result<()> {
        if observations.is_empty() {
            return Ok(());
        }
        if observations.len() > 16 {
            return Err(Error::Invalid("facts"));
        }
        let (agent, project): (String, String) =
            sqlx::query_as("SELECT agent,project FROM mem_scopes WHERE ns=? AND scope=?")
                .bind(&self.ns)
                .bind(scope)
                .fetch_one(&mut *c)
                .await?;
        for o in observations {
            if !o.valid() {
                return Err(Error::Invalid("fact"));
            }
            let domain = match o.scope {
                Layer::Thread => scope,
                Layer::Agent => &agent,
                Layer::Project if project != "__none__" => &project,
                _ => return Err(Error::Invalid("project fact")),
            };
            let fact = hash(&(layer(o.scope), &project, domain, &o.key))?;
            sqlx::query("INSERT INTO mem_facts(ns,scope,summary_id,fact_id,layer,name,value,expires) VALUES(?,?,?,?,?,?,?,?)")
                .bind(&self.ns).bind(scope).bind(id).bind(fact).bind(layer(o.scope)).bind(&o.key).bind(&o.value).bind(&o.expires_at).execute(&mut *c).await?;
        }
        Ok(())
    }

    // Merge repeated observations by stable key. Active coverage and controls are
    // read in the same snapshot as raw history. An expired value never resurrects an older one.
    pub(crate) async fn dream(
        &self,
        c: &mut SqliteConnection,
        scope: &Scope,
        current: Option<&str>,
    ) -> Result<Vec<Candidate>> {
        let rows=sqlx::query_as::<_,(String,String,String,String,Option<String>,String,i64,bool,String,bool,String,i64)>(
            "WITH active AS (
              SELECT c.ns,c.scope,c.summary_id,max(r.at_us) at_us,max(r.turn=ifnull(?1,'')) cur,json_group_array(r.id) refs
              FROM mem_scopes p JOIN mem_coverage c USING(ns,scope) JOIN mem_records r USING(ns,scope,unit)
              WHERE p.ns=?2 AND p.project=?3 AND EXISTS(SELECT 1 FROM mem_facts f
                WHERE (f.ns,f.scope,f.summary_id)=(c.ns,c.scope,c.summary_id))
              GROUP BY c.scope,c.summary_id)
             SELECT f.fact_id,f.layer,f.name,f.value,f.expires,a.summary_id,a.at_us,a.cur,a.refs,
               EXISTS(SELECT 1 FROM mem_muted m JOIN mem_inputs original USING(ns,scope,unit)
                WHERE (original.ns,original.scope,original.summary_id)=(a.ns,a.scope,a.summary_id)
                AND m.fact_id<>f.fact_id),
               (SELECT json_group_array(json(o.payload)) FROM mem_overrides o WHERE (o.ns,o.fact_id)=(f.ns,f.fact_id)),
               (SELECT count(*) FROM mem_edits e WHERE (e.ns,e.fact_id)=(f.ns,f.fact_id))
             FROM active a JOIN mem_facts f USING(ns,scope,summary_id) JOIN mem_scopes p USING(ns,scope)
             WHERE (f.layer='project' OR (f.layer='agent' AND p.agent=?4) OR (f.layer='thread' AND p.scope=?5))
             ORDER BY a.at_us DESC,a.summary_id,f.fact_id")
            .bind(current).bind(&self.ns).bind(&scope.project).bind(&scope.agent).bind(scope.key()?).fetch_all(&mut *c).await?;
        let mut candidates = BTreeMap::<String, Candidate>::new();
        for (id, kind, name, value, expires, summary_id, at, cur, refs, muted, edits, edit_count) in
            rows
        {
            let observed = DateTime::from_timestamp_micros(at)
                .ok_or(Error::Invalid("time"))?
                .to_rfc3339();
            if let Some(prev) = candidates.get_mut(&id) {
                prev.fact.revision += 1;
                if prev.fact.value == value {
                    prev.fact.equivalent_to.push(summary_id)
                } else if prev.fact.observed_at.as_ref() == Some(&observed) {
                    prev.fact.conflicts_with.push(summary_id)
                } else {
                    prev.fact.replaces.push(summary_id)
                }
                continue;
            }
            let kind = match kind.as_str() {
                "thread" => Layer::Thread,
                "project" => Layer::Project,
                "agent" => Layer::Agent,
                _ => return Err(Error::Conflict),
            };
            let expired = expires
                .as_ref()
                .is_some_and(|e| DateTime::parse_from_rfc3339(e).is_ok_and(|d| d <= Utc::now()));
            let mut fact = Fact {
                fact_id: id.clone(),
                fact_key: name,
                value: Value::String(value),
                recorded_at: observed.clone(),
                observed_at: Some(observed),
                expires_at: expires,
                confidence: "observed".into(),
                state: "active".into(),
                replaces: vec![],
                conflicts_with: vec![],
                equivalent_to: vec![],
                source_refs: serde_json::from_str(&refs)?,
                revision: 1 + edit_count,
                corrected: false,
                pinned: false,
                deprioritized: false,
            };
            for edit in serde_json::from_str::<Vec<Edit>>(&edits)? {
                match edit.action {
                    Action::Forget => fact.state = "forgotten".into(),
                    Action::Correct { replacement } => {
                        fact.value = Value::String(replacement);
                        fact.corrected = true;
                    }
                    Action::Pin => fact.pinned = true,
                    Action::Deprioritize => fact.deprioritized = true,
                    _ => {}
                }
            }
            if (expired || muted) && !fact.corrected {
                fact.state = "inactive".into()
            }
            candidates.insert(
                id,
                Candidate {
                    layer: kind,
                    fact,
                    summary_id,
                    current: cur,
                },
            );
        }
        let mut result: Vec<_> = candidates
            .into_values()
            .filter(|item| item.fact.state == "active")
            .collect();
        result.sort_by_key(|v| {
            (
                !v.fact.pinned,
                v.fact.deprioritized,
                !v.fact.corrected,
                std::cmp::Reverse(v.fact.recorded_at.clone()),
            )
        });
        Ok(result)
    }

    pub async fn review(&self, scope: &Scope, kind: Layer) -> Result<Vec<Fact>> {
        let mut tx = self.read.begin().await?;
        let items = self.dream(&mut tx, scope, None).await?;
        tx.commit().await?;
        Ok(items
            .into_iter()
            .filter(|v| v.layer == kind)
            .take(80)
            .map(|v| v.fact)
            .collect())
    }

    pub async fn change(
        &self,
        scope: &Scope,
        kind: Layer,
        fact_id: &str,
        operation: &str,
        expected: i64,
        action: Action,
    ) -> Result<Receipt> {
        let key = scope.key()?;
        let mut tx = self.write.begin_with("BEGIN IMMEDIATE").await?;
        let edit = Edit {
            fact_id: fact_id.into(),
            operation_id: operation.into(),
            revision: expected.checked_add(1).ok_or(Error::Conflict)?,
            action,
        };
        let existing: Option<String> =
            sqlx::query_scalar("SELECT payload FROM mem_edits WHERE ns=? AND op=?")
                .bind(&self.ns)
                .bind(operation)
                .fetch_optional(&mut *tx)
                .await?;
        if let Some(payload) = existing {
            if payload != serde_json::to_string(&edit)? {
                return Err(Error::Conflict);
            }
        } else {
            if !self.dream(&mut tx, scope, None).await?.iter().any(|v| {
                v.layer == kind && v.fact.fact_id == fact_id && v.fact.revision == expected
            }) {
                return Err(Error::Stale);
            }
            self.register(&mut tx, scope).await?;
            self.apply_edit(&mut tx, &key, &edit, true).await?;
        }
        tx.commit().await?;
        Ok(Receipt {
            operation_id: operation.into(),
            revision: edit.revision,
        })
    }

    pub(crate) async fn apply_edit(
        &self,
        c: &mut SqliteConnection,
        key: &str,
        edit: &Edit,
        publish: bool,
    ) -> Result<()> {
        uuid::Uuid::parse_str(&edit.operation_id).map_err(|_| Error::Invalid("edit id"))?;
        if edit.revision < 2 || edit.revision > i64::MAX / 2 || edit.fact_id.len() != 64 {
            return Err(Error::Invalid("revision"));
        }
        let field = match &edit.action {
            Action::Correct { replacement }
                if replacement.trim().is_empty() || replacement.chars().count() > 2000 =>
            {
                return Err(Error::Invalid("replacement"))
            }
            Action::Correct { .. } | Action::ClearCorrection => "value",
            Action::Pin | Action::Unpin => "pin",
            Action::Deprioritize | Action::RestorePriority => "priority",
            Action::Forget => "forget",
        };
        let payload = serde_json::to_string(edit)?;
        let n=sqlx::query("INSERT OR IGNORE INTO mem_edits(ns,op,fact_id,revision,field,payload) VALUES(?,?,?,?,?,?)")
            .bind(&self.ns).bind(&edit.operation_id).bind(&edit.fact_id).bind(edit.revision).bind(field).bind(&payload).execute(&mut *c).await?;
        if n.rows_affected() > 0 {
            self.changed(c, key, "edit", &edit.operation_id, publish)
                .await?
        } else {
            let prior: String =
                sqlx::query_scalar("SELECT payload FROM mem_edits WHERE ns=? AND op=?")
                    .bind(&self.ns)
                    .bind(&edit.operation_id)
                    .fetch_one(c)
                    .await?;
            if prior != payload {
                return Err(Error::Conflict);
            }
        }
        Ok(())
    }
}
