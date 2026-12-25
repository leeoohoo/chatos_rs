// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Device-local memory. The caller binds one authenticated owner/source, never a model secret.
//! Host IPC and transport credentials are deliberately outside this crate.
// Older devices saved manager wakes as the first user record of a runtime
// turn. Exclude that whole turn, including a possible assistant checkpoint.
// Real messages use the originating root message as both conversation and turn.
macro_rules! legacy_wake {
    () => { "r.turn='agent:' || r.conversation || ':turn:1'
                 AND r.id='client-agent:' || r.conversation || ':message:1'
                 AND r.body IN ('请处理本次私聊消息。','后台任务结果已送达。',
                                'Handle the current private message.','Background task result received.')" };
}

mod archive;
mod dream;
mod history;
mod overview;
mod recall;
pub mod replica;
mod summary;
pub mod sync;

use chrono::DateTime;
use memory_engine_sdk::EngineRecord;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use sqlx::{PgConnection, PgPool};

pub use history::TranscriptPage;
pub use overview::MemoryOverview;
pub use summary::{Generation, SummaryInput};

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("local memory storage: {0}")]
    Storage(#[from] sqlx::Error),
    #[error("invalid local memory serialization")]
    Encoding(#[from] serde_json::Error),
    #[error("invalid local memory {0}")]
    Invalid(&'static str),
    #[error("local memory identity conflict")]
    Conflict,
    #[error("local memory changed during processing")]
    Stale,
    #[error("memory sync authentication failed")]
    Authentication,
}
pub type Result<T> = std::result::Result<T, Error>;

#[derive(Clone)]
pub struct LocalMemory {
    read: PgPool,
    write: PgPool,
    owner: String,
    source: String,
    ns: String,
    summary_enabled: bool,
}

/// A thread can carry multiple project partitions. Never infer one from the latest message.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Scope {
    pub thread: String,
    pub agent: String,
    pub project: String,
}

fn checked(s: &str) -> Result<&str> {
    if s.is_empty() || s.trim() != s || s.len() > 1024 || s.chars().any(char::is_control) {
        return Err(Error::Invalid("identifier"));
    }
    Ok(s)
}
fn hash(value: &impl Serialize) -> Result<String> {
    Ok(format!("{:x}", Sha256::digest(serde_json::to_vec(value)?)))
}

impl Scope {
    pub fn key(&self) -> Result<String> {
        checked(&self.thread)?;
        checked(&self.agent)?;
        if self.project != "__none__" {
            checked(
                self.project
                    .strip_prefix("project:")
                    .ok_or(Error::Invalid("project"))?,
            )?;
        }
        hash(self)
    }
    fn unit(&self, conversation: &str, turn: &str) -> Result<String> {
        hash(&(self, checked(conversation)?, checked(turn)?))
    }
}

/// Versioned, allowlisted text projection. No arbitrary model/response metadata, tool
/// payloads, credentials, local filesystem grants or resumable task state on the wire.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Message {
    id: String,
    conversation: String,
    turn: String,
    role: String,
    text: String,
    created_at: String,
    thread_kind: String,
    ui_id: Option<String>,
}
impl Message {
    fn validate(&self) -> Result<i64> {
        for id in [&self.id, &self.conversation, &self.turn, &self.thread_kind] {
            checked(id)?;
        }
        if let Some(id) = &self.ui_id {
            checked(id)?;
        }
        if !matches!(self.role.as_str(), "user" | "assistant") || self.text.len() > 4 * 1024 * 1024
        {
            return Err(Error::Invalid("message"));
        }
        let at = DateTime::parse_from_rfc3339(&self.created_at)
            .map_err(|_| Error::Invalid("timestamp"))?;
        Ok(at.timestamp_micros())
    }

    fn into_record(self, db: &LocalMemory, scope: &Scope) -> EngineRecord {
        EngineRecord {
            id: self.id,
            tenant_id: db.owner.clone(),
            source_id: db.source.clone(),
            thread_id: scope.thread.clone(),
            role: self.role,
            content: self.text,
            created_at: self.created_at,
            external_record_id: None,
            record_type: "message".into(),
            structured_payload: None,
            summary_status: "pending".into(),
            summary_id: None,
            summarized_at: None,
            metadata: Some(
                json!({"agent_id":scope.agent,"conversation_id":self.conversation,
                "conversation_turn_id":self.turn,"thread_kind":self.thread_kind,"ui_message_id":self.ui_id,
                "memory_project_id":scope.project.strip_prefix("project:")}),
            ),
        }
    }
}

impl LocalMemory {
    /// Share the Host reader pool and serialized writer. Installation is opt-in and atomic.
    pub async fn open(read: PgPool, write: PgPool, owner: &str, source: &str) -> Result<Self> {
        let ns = hash(&(checked(owner)?, checked(source)?))?;
        let mut tx = write.begin().await?;
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended(current_schema()::text,0))")
            .execute(&mut *tx)
            .await?;
        let installed: bool = sqlx::query_scalar("SELECT to_regclass('mem_accounts') IS NOT NULL")
            .fetch_one(&mut *tx)
            .await?;
        if !installed {
            sqlx::raw_sql(include_str!("schema.sql"))
                .execute(&mut *tx)
                .await?;
        }
        sqlx::query("INSERT INTO mem_accounts(ns) VALUES($1) ON CONFLICT DO NOTHING")
            .bind(&ns)
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
        Ok(Self {
            read,
            write,
            owner: owner.into(),
            source: source.into(),
            ns,
            summary_enabled: false,
        })
    }
    pub fn owner(&self) -> &str {
        &self.owner
    }
    pub fn source(&self) -> &str {
        &self.source
    }
    pub async fn epoch(&self) -> Result<i64> {
        Ok(
            sqlx::query_scalar("SELECT epoch FROM mem_accounts WHERE ns=$1")
                .bind(&self.ns)
                .fetch_one(&self.read)
                .await?,
        )
    }
    async fn register(&self, c: &mut PgConnection, s: &Scope) -> Result<String> {
        let key = s.key()?;
        let other: bool = sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM mem_scopes WHERE ns=$1 AND thread=$2 AND agent<>$3)",
        )
        .bind(&self.ns)
        .bind(&s.thread)
        .bind(&s.agent)
        .fetch_one(&mut *c)
        .await?;
        if other {
            return Err(Error::Conflict);
        }
        sqlx::query(
            "INSERT INTO mem_scopes(ns,scope,thread,agent,project) VALUES($1,$2,$3,$4,$5) ON CONFLICT DO NOTHING",
        )
        .bind(&self.ns)
        .bind(&key)
        .bind(&s.thread)
        .bind(&s.agent)
        .bind(&s.project)
        .execute(c)
        .await?;
        Ok(key)
    }
    pub async fn ensure_scope(&self, s: &Scope) -> Result<()> {
        let mut tx = self.write.begin().await?;
        self.register(&mut tx, s).await?;
        tx.commit().await?;
        Ok(())
    }
    async fn changed(
        &self,
        c: &mut PgConnection,
        key: &str,
        kind: &str,
        id: &str,
        publish: bool,
    ) -> Result<()> {
        sqlx::query("UPDATE mem_accounts SET epoch=epoch+1 WHERE ns=$1")
            .bind(&self.ns)
            .execute(&mut *c)
            .await?;
        if publish {
            sqlx::query("INSERT INTO mem_changes(ns,scope,kind,target,op) VALUES($1,$2,$3,$4,$5)")
                .bind(&self.ns)
                .bind(key)
                .bind(kind)
                .bind(id)
                .bind(uuid::Uuid::new_v4().to_string())
                .execute(c)
                .await?;
        }
        Ok(())
    }

    /// Import a page from a trusted, filtered export or committed Host outbox. Replaying
    /// the page is harmless. A scope mismatch rolls the entire page back.
    pub async fn import(&self, scope: &Scope, records: &[EngineRecord]) -> Result<usize> {
        let mut tx = self.write.begin().await?;
        let key = self.register(&mut tx, scope).await?;
        let mut inserted = 0;
        for r in records {
            if r.tenant_id != self.owner
                || r.source_id != self.source
                || r.thread_id != scope.thread
            {
                return Err(Error::Conflict);
            }
            let meta = r.metadata.as_ref().unwrap_or(&Value::Null);
            if meta["agent_id"].as_str() != Some(&scope.agent)
                || meta["tenant_id"].as_str().is_some_and(|s| s != self.owner)
            {
                return Err(Error::Conflict);
            }
            let project = record_project(meta)?;
            if project != scope.project {
                return Err(Error::Conflict);
            }
            if !matches!(r.role.as_str(), "user" | "assistant")
                || r.record_type != "message"
                || meta["hidden"] == true
                || meta["ui_message_metadata"]["hidden"] == true
                || meta["response_status"] == "tool_calls"
                || !meta["tool_calls"].is_null()
                || meta["type"] == "session_summary"
                || meta["kind"] == "requirement_survey_status"
            {
                continue;
            }
            let required = |name: &str| {
                meta[name]
                    .as_str()
                    .map(str::to_owned)
                    .ok_or(Error::Invalid("conversation identity"))
            };
            let msg = Message {
                id: r.id.clone(),
                turn: required("conversation_turn_id")?,
                conversation: required("conversation_id")?,
                role: r.role.clone(),
                text: r.content.clone(),
                created_at: r.created_at.clone(),
                thread_kind: meta["thread_kind"]
                    .as_str()
                    .unwrap_or("conversation")
                    .into(),
                ui_id: meta["ui_message_id"].as_str().map(str::to_owned),
            };
            // A direct transcript replay has a stable message coordinate, whereas
            // older clients used an ephemeral outbox sequence for the record id.
            // Match only the same immutable message in the exact same partition.
            if msg.thread_kind == "client_agent" && msg.conversation == msg.turn
                && scope.thread.starts_with("client-agent:agent:")
                && sqlx::query_scalar::<_, bool>(
                    "SELECT EXISTS (SELECT 1 FROM mem_records WHERE ns=$1 AND scope=$2
                     AND conversation=$3 AND turn=$3 AND at_us=$4 AND body=$5 AND payload::json->>'role'=$6 AND id<>$7)")
                    .bind(&self.ns).bind(&key).bind(&msg.conversation).bind(msg.validate()?)
                    .bind(&msg.text).bind(&msg.role).bind(&msg.id).fetch_one(&mut *tx).await?
            {
                continue;
            }
            if self.put(&mut tx, scope, &key, &msg, true).await? {
                inserted += 1
            }
        }
        tx.commit().await?;
        Ok(inserted)
    }

    async fn put(
        &self,
        c: &mut PgConnection,
        s: &Scope,
        key: &str,
        m: &Message,
        publish: bool,
    ) -> Result<bool> {
        let at = m.validate()?;
        let unit = s.unit(&m.conversation, &m.turn)?;
        if self.is_forgotten(c, key, &unit).await? {
            return Ok(false);
        }
        let digest = hash(m)?;
        let inserted=sqlx::query("INSERT INTO mem_records(ns,scope,id,conversation,turn,unit,at_us,body,payload,digest,local_origin)
                VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11) ON CONFLICT(ns,scope,id) DO NOTHING")
            .bind(&self.ns).bind(key).bind(&m.id).bind(&m.conversation).bind(&m.turn).bind(&unit).bind(at)
            .bind(&m.text).bind(serde_json::to_string(m)?).bind(&digest).bind(publish).execute(&mut *c).await?.rows_affected();
        if inserted == 0 {
            let existing: String = sqlx::query_scalar(
                "SELECT digest FROM mem_records WHERE ns=$1 AND scope=$2 AND id=$3",
            )
            .bind(&self.ns)
            .bind(key)
            .bind(&m.id)
            .fetch_one(c)
            .await?;
            if existing != digest {
                return Err(Error::Conflict);
            }
            return Ok(false);
        }
        self.invalidate_unit(c, key, &unit).await?;
        self.changed(c, key, "message", &m.id, publish).await?;
        if publish {
            self.schedule(c, key, false).await?;
        }
        Ok(true)
    }

    /// Remove a complete turn from the memory projection (not the user's chat database).
    /// This is also valid before the original turn has arrived on a new device.
    pub async fn forget(&self, s: &Scope, conversation: &str, turn: &str) -> Result<()> {
        let mut tx = self.write.begin().await?;
        let key = self.register(&mut tx, s).await?;
        self.withdraw(&mut tx, &key, &s.unit(conversation, turn)?, true)
            .await?;
        tx.commit().await?;
        Ok(())
    }
    async fn is_forgotten(&self, c: &mut PgConnection, key: &str, unit: &str) -> Result<bool> {
        Ok(sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM mem_forgotten WHERE ns=$1 AND scope=$2 AND unit=$3)",
        )
        .bind(&self.ns)
        .bind(key)
        .bind(unit)
        .fetch_one(c)
        .await?)
    }
    async fn withdraw(
        &self,
        c: &mut PgConnection,
        key: &str,
        unit: &str,
        publish: bool,
    ) -> Result<()> {
        if sqlx::query(
            "INSERT INTO mem_forgotten(ns,scope,unit) VALUES($1,$2,$3) ON CONFLICT DO NOTHING",
        )
        .bind(&self.ns)
        .bind(key)
        .bind(unit)
        .execute(&mut *c)
        .await?
        .rows_affected()
            == 0
        {
            return Ok(());
        }
        self.invalidate_unit(c, key, unit).await?;
        sqlx::query("DELETE FROM mem_records WHERE ns=$1 AND scope=$2 AND unit=$3")
            .bind(&self.ns)
            .bind(key)
            .bind(unit)
            .execute(&mut *c)
            .await?;
        self.changed(c, key, "forget", unit, publish).await
    }
}

pub fn record_project(meta: &Value) -> Result<String> {
    let normalize = |v: &Value| -> Result<String> {
        if v.is_null() {
            return Ok("__none__".into());
        }
        let p = v.as_str().ok_or(Error::Invalid("project"))?;
        Ok(format!(
            "project:{}",
            checked(p.strip_prefix("project:").unwrap_or(p))?
        ))
    };
    let bound = normalize(&meta["thread_project_aggregation_id"])?;
    let declared = match meta.get("memory_project_id") {
        Some(value) => normalize(value)?,
        None => bound.clone(),
    };
    if bound != "__none__" && bound != declared {
        return Err(Error::Conflict);
    }
    Ok(declared)
}
