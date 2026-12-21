// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! One-way, explicitly requested migration from a legacy server.
//! Each line is an exact UTF-8 projection. Hash the ordered concatenation
//! of its binary SHA-256 digests, without JSON reserialization.
use serde::{Deserialize, Serialize};

pub const PATH: &str = "/api/memory-engine/v1/device-history";
pub const PAGE_SIZE: usize = 64;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Cursor {
    pub after: String,
    pub digest: String,
    pub total: i64,
    pub epoch: i64,
}
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Page {
    pub owner: String,
    pub source: String,
    pub after: Option<String>,
    pub digest: String,
    pub total: i64,
    pub epoch: i64,
    pub lines: Vec<String>,
    pub more: bool,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Entry {
    pub id: String,
    pub thread: String,
    pub conversation: String,
    pub project: String,
    pub role: String,
    pub text: String,
    pub created_at: String,
}
