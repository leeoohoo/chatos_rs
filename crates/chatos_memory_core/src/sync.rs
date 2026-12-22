// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Opt-in encrypted replication. Transport is an opaque, per-account append log.
//! The separate device-pairing layer supplies a random 256-bit sync key, never a provider key.
use super::*;
use crate::summary::Summary;
use ring::{
    aead,
    rand::{SecureRandom, SystemRandom},
};

pub struct SyncKey(aead::LessSafeKey);
impl SyncKey {
    pub fn new(secret: &[u8; 32]) -> Result<Self> {
        let key =
            aead::UnboundKey::new(&aead::AES_256_GCM, secret).map_err(|_| Error::Authentication)?;
        Ok(Self(aead::LessSafeKey::new(key)))
    }
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub struct Envelope {
    pub op: String,
    pub nonce: [u8; 12],
    pub ciphertext: Vec<u8>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Change {
    scope: Scope,
    action: Action,
}
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Action {
    Message(Message),
    Forget(String),
    Summary(Summary),
    Edit(dream::Edit),
}

pub struct Upload {
    ns: String,
    after: i64,
    through: i64,
    pub envelopes: Vec<Envelope>,
}

const MAX_EVENT_BYTES: usize = 8 * 1024 * 1024;
const MAX_PAGE: usize = 128;

fn aad(ns: &str, op: &str) -> Result<aead::Aad<Vec<u8>>> {
    uuid::Uuid::parse_str(op).map_err(|_| Error::Invalid("sync operation"))?;
    Ok(aead::Aad::from(serde_json::to_vec(&(
        "chatos-memory-v1",
        ns,
        op,
    ))?))
}
impl SyncKey {
    fn seal(&self, ns: &str, op: String, change: Change) -> Result<Envelope> {
        let mut ciphertext = serde_json::to_vec(&change)?;
        if ciphertext.len() > MAX_EVENT_BYTES {
            return Err(Error::Invalid("sync event size"));
        }
        let mut nonce = [0; 12];
        SystemRandom::new()
            .fill(&mut nonce)
            .map_err(|_| Error::Authentication)?;
        self.0
            .seal_in_place_append_tag(
                aead::Nonce::assume_unique_for_key(nonce),
                aad(ns, &op)?,
                &mut ciphertext,
            )
            .map_err(|_| Error::Authentication)?;
        Ok(Envelope {
            op,
            nonce,
            ciphertext,
        })
    }
    fn open(&self, ns: &str, env: &Envelope) -> Result<Change> {
        if env.ciphertext.len() > MAX_EVENT_BYTES + 16 {
            return Err(Error::Invalid("sync event size"));
        }
        let mut buf = env.ciphertext.clone();
        let clear = self
            .0
            .open_in_place(
                aead::Nonce::assume_unique_for_key(env.nonce),
                aad(ns, &env.op)?,
                &mut buf,
            )
            .map_err(|_| Error::Authentication)?;
        Ok(serde_json::from_slice(clear)?)
    }
}

impl LocalMemory {
    /// Retry until the relay has acknowledged every op ID, then call confirm_upload.
    /// The op ID survives retries even though each encryption uses a fresh nonce.
    pub async fn prepare_upload(&self, key: &SyncKey, limit: usize) -> Result<Option<Upload>> {
        let mut tx = self
            .read
            .begin_with("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
            .await?;
        let after =
            sqlx::query_scalar::<_, i64>("SELECT push_cursor FROM mem_accounts WHERE ns=$1")
                .bind(&self.ns)
                .fetch_one(&mut *tx)
                .await?;
        let rows=sqlx::query_as::<_,(i64,String,String,String,String,String,Option<String>)>(
            "SELECT l.seq,l.op,s.thread,s.agent,s.project,l.kind,
                CASE l.kind WHEN 'message' THEN r.payload WHEN 'summary' THEN m.payload WHEN 'edit' THEN e.payload ELSE l.target END
             FROM mem_changes l JOIN mem_scopes s USING(ns,scope)
             LEFT JOIN mem_edits e ON l.kind='edit' AND (e.ns,e.op)=(l.ns,l.target)
             LEFT JOIN mem_records r ON l.kind='message' AND (r.ns,r.scope,r.id)=(l.ns,l.scope,l.target)
             LEFT JOIN mem_summaries m ON l.kind='summary' AND (m.ns,m.scope,m.id)=(l.ns,l.scope,l.target)
             WHERE l.ns=$1 AND l.seq>$2 ORDER BY l.seq LIMIT $3")
            .bind(&self.ns).bind(after).bind(limit.clamp(1,MAX_PAGE) as i64).fetch_all(&mut *tx).await?;
        tx.commit().await?;
        if rows.is_empty() {
            return Ok(None);
        }
        let mut through = after;
        let mut bytes = 0usize;
        let mut envelopes = Vec::new();
        for (seq, op, thread, agent, project, kind, payload) in rows {
            let Some(payload) = payload else {
                through = seq;
                continue;
            }; // removed before delivery
            let action = match kind.as_str() {
                "message" => Action::Message(serde_json::from_str(&payload)?),
                "edit" => Action::Edit(serde_json::from_str(&payload)?),
                "summary" => Action::Summary(serde_json::from_str(&payload)?),
                "forget" => Action::Forget(payload),
                _ => return Err(Error::Invalid("sync operation")),
            };
            let envelope = key.seal(
                &self.ns,
                op,
                Change {
                    scope: Scope {
                        thread,
                        agent,
                        project,
                    },
                    action,
                },
            )?;
            bytes += envelope.ciphertext.len();
            if bytes > memory_engine_sdk::replication::MAX_CIPHERTEXT {
                break;
            }
            envelopes.push(envelope);
            through = seq;
        }
        Ok(Some(Upload {
            ns: self.ns.clone(),
            after,
            through,
            envelopes,
        }))
    }

    pub async fn confirm_upload(&self, page: Upload) -> Result<()> {
        if page.ns != self.ns {
            return Err(Error::Conflict);
        }
        let changed =
            sqlx::query("UPDATE mem_accounts SET push_cursor=$1 WHERE ns=$2 AND push_cursor=$3")
                .bind(page.through)
                .bind(&self.ns)
                .bind(page.after)
                .execute(&self.write)
                .await?;
        if changed.rows_affected() == 0 {
            return Err(Error::Stale);
        }
        Ok(())
    }
    pub async fn pull_cursor(&self) -> Result<i64> {
        Ok(
            sqlx::query_scalar("SELECT pull_cursor FROM mem_accounts WHERE ns=$1")
                .bind(&self.ns)
                .fetch_one(&self.read)
                .await?,
        )
    }

    /// A successful relay page contains sequential entries after the requested cursor.
    /// Decrypt before taking a writer and advance the cursor in the apply transaction.
    pub async fn apply_page(
        &self,
        key: &SyncKey,
        after: i64,
        events: &[(i64, Envelope)],
    ) -> Result<()> {
        if events.len() > MAX_PAGE || after < 0 {
            return Err(Error::Invalid("sync page"));
        }
        let mut cursor = after;
        let mut decoded = Vec::new();
        for (seq, env) in events {
            if cursor.checked_add(1) != Some(*seq) {
                return Err(Error::Invalid("sync sequence"));
            }
            decoded.push((&env.op, key.open(&self.ns, env)?));
            cursor = *seq;
        }
        let mut tx = self.write.begin().await?;
        let changed =
            sqlx::query("UPDATE mem_accounts SET pull_cursor=$1 WHERE ns=$2 AND pull_cursor=$3")
                .bind(cursor)
                .bind(&self.ns)
                .bind(after)
                .execute(&mut *tx)
                .await?;
        if changed.rows_affected() != 1 {
            return Err(Error::Stale);
        }
        for (op, event) in decoded {
            if sqlx::query("INSERT INTO mem_seen(ns,op) VALUES($1,$2) ON CONFLICT DO NOTHING")
                .bind(&self.ns)
                .bind(op)
                .execute(&mut *tx)
                .await?
                .rows_affected()
                == 0
            {
                continue;
            }
            let scope = self.register(&mut tx, &event.scope).await?;
            match event.action {
                Action::Forget(unit) => {
                    self.withdraw(&mut tx, &scope, checked(&unit)?, false)
                        .await?
                }
                Action::Message(m) => {
                    self.put(&mut tx, &event.scope, &scope, &m, false).await?;
                }
                Action::Edit(edit) => self.apply_edit(&mut tx, &scope, &edit, false).await?,
                Action::Summary(summary) => {
                    self.add_summary(&mut tx, &scope, &summary, false).await?
                }
            }
        }
        tx.commit().await?;
        Ok(())
    }
}
