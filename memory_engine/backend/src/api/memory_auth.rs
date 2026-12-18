// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use axum::{
    body::Body,
    http::{HeaderValue, Request, StatusCode},
    response::Response,
};
use chatos_service_runtime::http_body::{
    read_response_json_limited, read_response_preview_text_limited_or_message,
    ERROR_BODY_PREVIEW_LIMIT_BYTES, JSON_BODY_LIMIT_BYTES,
};
use chatos_service_runtime::{
    bearer_token_from_headers, classify_http_request_error, BearerTokenError, HttpRequestErrorKind,
};
use serde::Deserialize;

#[cfg(test)]
include!("historical_auth.rs");

const PRINCIPAL_TYPE_AGENT_ACCOUNT: &str = "agent_account";
const PRINCIPAL_TYPE_HUMAN_USER: &str = "human_user";

#[derive(Deserialize)]
struct UserServiceVerifyResponse {
    principal: MemoryPrincipal,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MemoryPrincipal {
    pub principal_type: String,
    pub user_id: Option<String>,
    #[cfg(test)]
    pub role: Option<String>,
    #[cfg(test)]
    pub owner_user_id: Option<String>,
}

pub(super) fn attach_refreshed_access_token(
    response: &mut Response,
    token: Option<String>,
) -> Result<(), (StatusCode, String)> {
    let Some(token) = token else { return Ok(()) };
    let value = HeaderValue::from_str(token.as_str()).map_err(|_| {
        (
            StatusCode::BAD_GATEWAY,
            "user_service returned an invalid refreshed access token header".to_string(),
        )
    })?;
    response.headers_mut().insert("x-access-token", value);
    Ok(())
}

pub(super) fn bearer_token_from_request(
    request: &Request<Body>,
) -> Result<Option<String>, (StatusCode, String)> {
    match bearer_token_from_headers(request.headers()) {
        Ok(token) => Ok(Some(token.to_string())),
        Err(BearerTokenError::MissingAuthorizationHeader) => Ok(None),
        Err(
            BearerTokenError::InvalidAuthorizationHeader | BearerTokenError::InvalidBearerToken,
        ) => Err((
            StatusCode::UNAUTHORIZED,
            "invalid authorization header".to_string(),
        )),
    }
}

pub(super) async fn verify_user_service_principal(
    token: &str,
    user_service_base_url: &str,
    client: &reqwest::Client,
) -> Result<(MemoryPrincipal, Option<String>), (StatusCode, String)> {
    let endpoint = format!(
        "{}/api/auth/verify",
        user_service_base_url.trim().trim_end_matches('/')
    );
    let response = client
        .get(endpoint)
        .bearer_auth(token.trim())
        .send()
        .await
        .map_err(|err| {
            let status = if classify_http_request_error(&err) == HttpRequestErrorKind::Timeout {
                StatusCode::GATEWAY_TIMEOUT
            } else {
                StatusCode::BAD_GATEWAY
            };
            (
                status,
                format!("verify token via user_service failed: {err}"),
            )
        })?;
    let status = response.status();
    if !status.is_success() {
        let body =
            read_response_preview_text_limited_or_message(response, ERROR_BODY_PREVIEW_LIMIT_BYTES)
                .await;
        return Err((
            StatusCode::UNAUTHORIZED,
            format!("invalid user token: {} {}", status.as_u16(), body),
        ));
    }
    let refreshed_access_token = response
        .headers()
        .get("x-access-token")
        .and_then(|value| value.to_str().ok())
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(ToOwned::to_owned);
    let payload =
        read_response_json_limited::<UserServiceVerifyResponse>(response, JSON_BODY_LIMIT_BYTES)
            .await
            .map_err(|err| {
                (
                    StatusCode::BAD_GATEWAY,
                    format!("parse user_service verify response failed: {err}"),
                )
            })?;
    match payload.principal.principal_type.as_str() {
        PRINCIPAL_TYPE_HUMAN_USER | PRINCIPAL_TYPE_AGENT_ACCOUNT => {}
        _ => {
            return Err((
                StatusCode::UNAUTHORIZED,
                "memory_engine requires a human user or agent account token".to_string(),
            ));
        }
    }
    Ok((payload.principal, refreshed_access_token))
}
