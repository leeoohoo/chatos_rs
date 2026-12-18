// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Wire contract for the opaque device log. No model configuration, service
//! token or recovery material is part of a signed packet.
use serde::{Deserialize, Serialize};

pub const PAGE_LIMIT: usize = 64;
pub const MAX_CIPHERTEXT: usize = 8 * 1024 * 1024 + 16;
pub const PACKET_LIMIT: usize = 14 * 1024 * 1024;
pub const CLOCK_SKEW_SECONDS: u64 = 300;
pub const SYNC_PATH: &str = "/api/memory-engine/v1/device-sync";

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct SealedEvent {
    pub op: String,
    pub nonce: String,
    pub ciphertext: String,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Action {
    Enroll {
        certificate: String,
    },
    Exchange {
        after: i64,
        events: Vec<SealedEvent>,
    },
    Revoke {
        target: String,
    },
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub owner: String,
    pub source: String,
    pub vault: String,
    pub device: String,
    pub issued: i64,
    pub request_id: String,
    pub action: Action,
}

impl Request {
    pub fn signing_bytes(&self) -> serde_json::Result<Vec<u8>> {
        serde_json::to_vec(&("chatos-device-request-v1", self))
    }
}

pub fn certificate_bytes(
    owner: &str,
    source: &str,
    vault: &str,
    device: &str,
) -> serde_json::Result<Vec<u8>> {
    serde_json::to_vec(&("chatos-device-enrollment-v1", owner, source, vault, device))
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Signed {
    pub request: Request,
    pub signature: String,
}

#[derive(Serialize, Deserialize, Default)]
#[serde(deny_unknown_fields)]
pub struct Response {
    pub request_id: String,
    pub devices: Vec<String>,
    pub acknowledged: Vec<String>,
    pub head: i64,
    pub events: Vec<(i64, SealedEvent)>,
}
