// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Device enrollment and transfer protocol. Desktop code keeps the device
//! credential in its native vault and authenticates only the public packet.
use crate::{
    sync::{Envelope, SyncKey, Upload},
    Error, LocalMemory, Result,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use memory_engine_sdk::replication::*;
use ring::{
    hmac,
    rand::{SecureRandom, SystemRandom},
    signature::{Ed25519KeyPair, KeyPair},
};
use serde::{Deserialize, Serialize};

fn random() -> Result<[u8; 32]> {
    let mut out = [0; 32];
    SystemRandom::new()
        .fill(&mut out)
        .map_err(|_| Error::Authentication)?;
    Ok(out)
}
fn decode<const N: usize>(value: &str) -> Result<[u8; N]> {
    B64.decode(value)
        .map_err(|_| Error::Authentication)?
        .try_into()
        .map_err(|_| Error::Authentication)
}
fn signing_key(seed: &[u8; 32]) -> Result<Ed25519KeyPair> {
    Ed25519KeyPair::from_seed_unchecked(seed).map_err(|_| Error::Authentication)
}

pub fn recovery_code() -> Result<String> {
    Ok(format!("CHM1-{}", B64.encode(random()?)))
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Credential {
    owner: String,
    source: String,
    vault: String,
    encryption: String,
    device_seed: String,
}

pub struct Replica {
    stored: Credential,
    signing: Ed25519KeyPair,
}
pub enum Transfer {
    Enroll(String),
    Exchange,
    Revoke(String),
}

pub struct Pending {
    request_id: String,
    vault: String,
    device: String,
    cipher: SyncKey,
    owner: String,
    source: String,
    after: i64,
    upload: Option<Upload>,
    exchange: bool,
    revoked: Option<String>,
}

#[derive(Serialize)]
pub struct Status {
    pub device: String,
    pub devices: Vec<String>,
    pub uploaded: usize,
    pub downloaded: usize,
    pub more: bool,
}

impl Replica {
    /// Retain only a certificate-bound device key and an independent AEAD key.
    /// The high-entropy recovery seed is never part of the saved credential.
    pub fn enroll(db: &LocalMemory, code: &str) -> Result<(Self, Transfer)> {
        let secret = decode::<32>(
            code.trim()
                .strip_prefix("CHM1-")
                .ok_or(Error::Authentication)?,
        )?;
        let derive = |label: &str| -> Result<[u8; 32]> {
            let key = hmac::Key::new(hmac::HMAC_SHA256, &secret);
            let msg = serde_json::to_vec(&(label, db.owner(), db.source()))?;
            hmac::sign(&key, &msg)
                .as_ref()
                .try_into()
                .map_err(|_| Error::Authentication)
        };
        let authority = signing_key(&derive("chatos-enrollment-v1")?)?;
        let vault = B64.encode(authority.public_key().as_ref());
        let seed = random()?;
        let signing = signing_key(&seed)?;
        let device = B64.encode(signing.public_key().as_ref());
        let certificate = authority.sign(&certificate_bytes(
            db.owner(),
            db.source(),
            &vault,
            &device,
        )?);
        let stored = Credential {
            owner: db.owner().into(),
            source: db.source().into(),
            vault,
            encryption: B64.encode(derive("chatos-encryption-v1")?),
            device_seed: B64.encode(seed),
        };
        Ok((
            Self { stored, signing },
            Transfer::Enroll(B64.encode(certificate.as_ref())),
        ))
    }
    pub fn credential(&self) -> Result<String> {
        Ok(B64.encode(serde_json::to_vec(&self.stored)?))
    }
    pub fn restore(db: &LocalMemory, value: &str) -> Result<Self> {
        let stored: Credential =
            serde_json::from_slice(&B64.decode(value).map_err(|_| Error::Authentication)?)?;
        if stored.owner != db.owner() || stored.source != db.source() {
            return Err(Error::Conflict);
        }
        let signing = signing_key(&decode(&stored.device_seed)?)?;
        Ok(Self { stored, signing })
    }
    pub fn device(&self) -> String {
        B64.encode(self.signing.public_key().as_ref())
    }
    pub async fn begin(&self, db: &LocalMemory, transfer: Transfer) -> Result<(Signed, Pending)> {
        let c = &self.stored;
        if c.owner != db.owner() || c.source != db.source() {
            return Err(Error::Conflict);
        }
        let bound: Option<String> = sqlx::query_scalar("SELECT vault FROM mem_replica WHERE ns=$1")
            .bind(&db.ns)
            .fetch_optional(&db.read)
            .await?;
        if bound.is_some_and(|v| v != c.vault) {
            return Err(Error::Conflict);
        }
        let cipher = SyncKey::new(&decode(&c.encryption)?)?;
        let mut upload = None;
        let after = db.pull_cursor().await?;
        let mut revoked = None;
        let exchange = matches!(transfer, Transfer::Exchange);
        let action = match transfer {
            Transfer::Enroll(certificate) => Action::Enroll { certificate },
            Transfer::Revoke(target) => {
                revoked = Some(target.clone());
                Action::Revoke { target }
            }
            Transfer::Exchange => {
                upload = db.prepare_upload(&cipher, PAGE_LIMIT).await?;
                let events = upload
                    .iter()
                    .flat_map(|u| &u.envelopes)
                    .map(|e| SealedEvent {
                        op: e.op.clone(),
                        nonce: B64.encode(e.nonce),
                        ciphertext: B64.encode(&e.ciphertext),
                    })
                    .collect();
                Action::Exchange { after, events }
            }
        };
        let request = Request {
            owner: c.owner.clone(),
            source: c.source.clone(),
            vault: c.vault.clone(),
            device: self.device(),
            request_id: uuid::Uuid::new_v4().to_string(),
            issued: chrono::Utc::now().timestamp(),
            action,
        };
        let signature = B64.encode(self.signing.sign(&request.signing_bytes()?).as_ref());
        let pending = Pending {
            request_id: request.request_id.clone(),
            vault: c.vault.clone(),
            device: self.device(),
            owner: c.owner.clone(),
            source: c.source.clone(),
            after,
            upload,
            cipher,
            exchange,
            revoked,
        };
        Ok((Signed { request, signature }, pending))
    }
}
impl Pending {
    pub fn id(&self) -> &str {
        &self.request_id
    }
    pub async fn complete(self, db: &LocalMemory, reply: Response) -> Result<Status> {
        let ops: Vec<_> = self
            .upload
            .iter()
            .flat_map(|p| p.envelopes.iter().map(|e| e.op.clone()))
            .collect();
        let count = reply.events.len();
        let end = self
            .after
            .checked_add(count as i64)
            .ok_or(Error::Conflict)?;
        let self_revoked = self.revoked.as_ref() == Some(&self.device);
        if db.owner() != self.owner
            || db.source() != self.source
            || self.request_id != reply.request_id
            || ops != reply.acknowledged
            || reply.head < end
            || count > PAGE_LIMIT
            || reply.devices.len() > 64
            || self_revoked == reply.devices.contains(&self.device)
            || self.revoked.is_some_and(|id| reply.devices.contains(&id))
            || reply.devices.iter().any(|id| decode::<32>(id).is_err())
            || (!self.exchange && count > 0)
            || (self.exchange && count == 0 && end < reply.head)
        {
            return Err(Error::Conflict);
        }
        let events = reply
            .events
            .into_iter()
            .map(|(seq, e)| {
                Ok((
                    seq,
                    Envelope {
                        op: e.op,
                        nonce: decode(&e.nonce)?,
                        ciphertext: B64
                            .decode(e.ciphertext)
                            .map_err(|_| Error::Authentication)?,
                    },
                ))
            })
            .collect::<Result<Vec<_>>>()?;
        let result=sqlx::query("INSERT INTO mem_replica(ns,vault) VALUES($1,$2) ON CONFLICT(ns) DO UPDATE SET vault=excluded.vault WHERE mem_replica.vault=excluded.vault")
            .bind(&db.ns).bind(&self.vault).execute(&db.write).await?;
        if result.rows_affected() != 1 {
            return Err(Error::Conflict);
        }
        // Never confirm a push on a corrupt pull. A crash between transactions
        // only retries stable operation IDs already deduplicated by the relay.
        if !events.is_empty() {
            db.apply_page(&self.cipher, self.after, &events).await?
        }
        let more = end < reply.head || self.upload.is_some();
        if let Some(upload) = self.upload {
            db.confirm_upload(upload).await?;
        }
        Ok(Status {
            device: self.device,
            devices: reply.devices,
            uploaded: ops.len(),
            downloaded: count,
            more,
        })
    }
}
