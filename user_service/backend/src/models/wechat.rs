// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::AuthUser;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WeChatMiniProgramLoginRequest {
    pub code: String,
    pub device_id: String,
    pub device_public_key: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WeChatMiniProgramDevelopmentLoginRequest {
    pub username: String,
    pub password: String,
    pub device_id: String,
    pub device_public_key: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum WeChatMiniProgramLoginResponse {
    Authenticated {
        token: String,
        user: AuthUser,
        client_session_id: String,
    },
    BindingRequired,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IssueWeChatBindTicketResponse {
    pub ticket_id: String,
    pub bind_ticket: String,
    pub scene: String,
    pub expires_in_seconds: i64,
    pub expires_at_unix: i64,
    pub qr_code_data_url: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClaimWeChatBindTicketRequest {
    pub code: String,
    pub bind_ticket: String,
    pub device_id: String,
    pub device_public_key: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceProofVerificationRequest {
    pub surface: String,
    pub method: String,
    pub target: String,
    pub body_sha512: String,
    pub client_session_id: String,
    pub device_id: String,
    pub timestamp: i64,
    pub nonce: String,
    pub signature_algorithm: String,
    pub signature: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClaimWeChatBindTicketResponse {
    pub status: String,
    pub claim_id: String,
    pub claim_secret: String,
    pub expires_at_unix: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WeChatBindClaimResultRequest {
    pub claim_secret: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum WeChatBindClaimResultResponse {
    PendingDesktopConfirmation,
    Authenticated {
        token: String,
        user: AuthUser,
        client_session_id: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConfirmWeChatBindTicketResponse {
    pub status: String,
    pub external_identity_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WeChatBindTicketStatusResponse {
    pub ticket_id: String,
    pub status: String,
    pub expires_at_unix: i64,
    pub claimed_at: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IssueWeChatDesktopLoginTicketRequest {
    pub device_name: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IssueWeChatDesktopLoginTicketResponse {
    pub ticket_id: String,
    pub poll_secret: String,
    pub scene: String,
    pub expires_in_seconds: i64,
    pub expires_at_unix: i64,
    pub qr_code_data_url: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClaimWeChatDesktopLoginRequest {
    pub code: String,
    pub login_ticket: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClaimWeChatDesktopLoginResponse {
    pub status: String,
    pub claim_id: String,
    pub confirmation_secret: String,
    pub device_name: String,
    pub account_display_name: String,
    pub expires_at_unix: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConfirmWeChatDesktopLoginRequest {
    pub confirmation_secret: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConfirmWeChatDesktopLoginResponse {
    pub status: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WeChatDesktopLoginResultRequest {
    pub poll_secret: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum WeChatDesktopLoginResultResponse {
    Pending,
    Authenticated { token: String, user: AuthUser },
}
