// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::net::{IpAddr, SocketAddr};
use std::num::NonZeroUsize;
use std::time::Duration;

use chatos_service_runtime::{
    env_text as read_env, validate_production_secret, DEFAULT_MEMORY_ENGINE_OPERATOR_TOKEN,
};

#[derive(Debug, Clone)]
pub struct AppConfig {
    pub host: IpAddr,
    pub port: u16,
    pub otlp_endpoint: Option<String>,
    pub otlp_trace_sample_ratio: f64,
    pub otlp_export_timeout: Duration,
    pub database_url: String,
    pub jwt_secret: String,
    pub jwt_issuer: String,
    pub user_service_audience: String,
    pub user_access_ttl_seconds: i64,
    pub password_worker_concurrency: Option<NonZeroUsize>,
    pub super_admin_username: String,
    pub super_admin_password: String,
    pub super_admin_display_name: String,
    pub allow_empty_database_admin_creation: bool,
    pub memory_engine_internal_api_secret: Option<String>,
    pub downstream_request_timeout_ms: i64,
    pub harness_provisioning_enabled: bool,
    pub harness_base_url: Option<String>,
    pub harness_synthetic_email_domain: String,
    pub harness_space_prefix: String,
    pub harness_request_timeout_ms: i64,
    pub harness_project_pat_prefix: String,
    pub smtp_host: Option<String>,
    pub smtp_port: u16,
    pub smtp_username: Option<String>,
    pub smtp_password: Option<String>,
    pub email_from: Option<String>,
    pub email_from_name: String,
    pub registration_code_ttl_seconds: i64,
    pub registration_code_resend_seconds: i64,
    pub registration_code_hourly_limit: i64,
    pub registration_code_max_attempts: i64,
    pub login_max_failed_attempts: i64,
    pub login_failure_window_seconds: i64,
    pub login_lockout_seconds: i64,
    pub wechat_mini_program_app_id: Option<String>,
    pub wechat_mini_program_app_secret: Option<String>,
    pub wechat_mini_program_identity_hash_secret: Option<String>,
    pub wechat_mini_program_api_base_url: String,
    pub wechat_mini_program_env_version: String,
    pub wechat_mini_program_development_login_enabled: bool,
    pub wechat_mini_program_request_timeout_ms: i64,
    pub wechat_mini_program_bind_ticket_ttl_seconds: i64,
    pub wechat_mini_program_client_session_ttl_seconds: i64,
    pub retention_interval: Duration,
    pub retention_batch_size: usize,
}

impl AppConfig {
    pub fn from_env() -> Result<Self, String> {
        let database_url = read_env("USER_SERVICE_DATABASE_URL")
            .ok_or_else(|| "USER_SERVICE_DATABASE_URL is required".to_string())?;
        let otlp_endpoint = optional_text("USER_SERVICE_OTEL_EXPORTER_OTLP_ENDPOINT");
        if let Some(endpoint) = otlp_endpoint.as_deref() {
            require_http_endpoint("USER_SERVICE_OTEL_EXPORTER_OTLP_ENDPOINT", endpoint)?;
        }
        let otlp_trace_sample_ratio = 0.1;
        let otlp_export_timeout_ms = 5_000;
        let config = Self {
            host: read_env("USER_SERVICE_HOST")
                .unwrap_or_else(|| "127.0.0.1".to_string())
                .parse()
                .map_err(|err| format!("invalid USER_SERVICE_HOST: {err}"))?,
            port: required_u16("USER_SERVICE_PORT")?,
            otlp_endpoint,
            otlp_trace_sample_ratio,
            otlp_export_timeout: Duration::from_millis(otlp_export_timeout_ms),
            database_url,
            jwt_secret: required_text("USER_SERVICE_JWT_SECRET")?,
            jwt_issuer: required_text("USER_SERVICE_JWT_ISSUER")?,
            user_service_audience: required_text("USER_SERVICE_USER_AUDIENCE")?,
            user_access_ttl_seconds: required_i64("USER_SERVICE_USER_ACCESS_TTL_SECONDS")?,
            password_worker_concurrency: optional_usize(
                "USER_SERVICE_PASSWORD_WORKER_CONCURRENCY",
            )?
            .map(|value| {
                NonZeroUsize::new(value).ok_or_else(|| {
                    "USER_SERVICE_PASSWORD_WORKER_CONCURRENCY must be greater than zero".to_string()
                })
            })
            .transpose()?,
            super_admin_username: required_text("USER_SERVICE_SUPER_ADMIN_USERNAME")?,
            super_admin_password: required_text("USER_SERVICE_SUPER_ADMIN_PASSWORD")?,
            super_admin_display_name: required_text("USER_SERVICE_SUPER_ADMIN_DISPLAY_NAME")?,
            allow_empty_database_admin_creation: required_bool(
                "USER_SERVICE_ALLOW_EMPTY_DATABASE_ADMIN_CREATION",
            )?,
            memory_engine_internal_api_secret: Some(required_text(
                "USER_SERVICE_MEMORY_ENGINE_INTERNAL_API_SECRET",
            )?),
            downstream_request_timeout_ms: 5_000,
            harness_provisioning_enabled: required_bool(
                "USER_SERVICE_HARNESS_PROVISIONING_ENABLED",
            )?,
            harness_base_url: optional_text("USER_SERVICE_HARNESS_BASE_URL"),
            harness_synthetic_email_domain: required_text(
                "USER_SERVICE_HARNESS_SYNTHETIC_EMAIL_DOMAIN",
            )?,
            harness_space_prefix: required_text("USER_SERVICE_HARNESS_SPACE_PREFIX")?,
            harness_request_timeout_ms: 5_000,
            harness_project_pat_prefix: required_text("USER_SERVICE_HARNESS_PROJECT_PAT_PREFIX")?,
            smtp_host: optional_text("USER_SERVICE_SMTP_HOST"),
            smtp_port: required_u16("USER_SERVICE_SMTP_PORT")?,
            smtp_username: optional_text("USER_SERVICE_SMTP_USERNAME"),
            smtp_password: optional_text("USER_SERVICE_SMTP_PASSWORD"),
            email_from: optional_text("USER_SERVICE_EMAIL_FROM"),
            email_from_name: required_text("USER_SERVICE_EMAIL_FROM_NAME")?,
            registration_code_ttl_seconds: required_i64("USER_SERVICE_REGISTER_CODE_TTL_SECONDS")?,
            registration_code_resend_seconds: required_i64(
                "USER_SERVICE_REGISTER_CODE_RESEND_SECONDS",
            )?,
            registration_code_hourly_limit: required_i64(
                "USER_SERVICE_REGISTER_CODE_HOURLY_LIMIT",
            )?,
            registration_code_max_attempts: required_i64(
                "USER_SERVICE_REGISTER_CODE_MAX_ATTEMPTS",
            )?,
            login_max_failed_attempts: required_i64("USER_SERVICE_LOGIN_MAX_FAILED_ATTEMPTS")?,
            login_failure_window_seconds: required_i64(
                "USER_SERVICE_LOGIN_FAILURE_WINDOW_SECONDS",
            )?,
            login_lockout_seconds: required_i64("USER_SERVICE_LOGIN_LOCKOUT_SECONDS")?,
            wechat_mini_program_app_id: optional_text("USER_SERVICE_WECHAT_MINI_PROGRAM_APP_ID"),
            wechat_mini_program_app_secret: optional_text(
                "USER_SERVICE_WECHAT_MINI_PROGRAM_APP_SECRET",
            ),
            wechat_mini_program_identity_hash_secret: optional_text(
                "USER_SERVICE_WECHAT_MINI_PROGRAM_IDENTITY_HASH_SECRET",
            ),
            wechat_mini_program_api_base_url: required_text(
                "USER_SERVICE_WECHAT_MINI_PROGRAM_API_BASE_URL",
            )?,
            wechat_mini_program_env_version: required_text(
                "USER_SERVICE_WECHAT_MINI_PROGRAM_ENV_VERSION",
            )?
            .to_ascii_lowercase(),
            wechat_mini_program_development_login_enabled: optional_bool(
                "USER_SERVICE_WECHAT_MINI_PROGRAM_DEVELOPMENT_LOGIN_ENABLED",
            )?
            .unwrap_or(false),
            wechat_mini_program_request_timeout_ms: 5_000,
            wechat_mini_program_bind_ticket_ttl_seconds: required_i64(
                "USER_SERVICE_WECHAT_MINI_PROGRAM_BIND_TICKET_TTL_SECONDS",
            )?
            .clamp(60, 300),
            wechat_mini_program_client_session_ttl_seconds: required_i64(
                "USER_SERVICE_WECHAT_MINI_PROGRAM_CLIENT_SESSION_TTL_SECONDS",
            )?
            .clamp(900, 2_592_000),
            retention_interval: Duration::from_secs(60),
            retention_batch_size: 500,
        };

        validate_login_throttle_config(&config)?;
        validate_wechat_mini_program_config(&config)?;

        validate_production_secret(
            "USER_SERVICE_SECRET_KEY",
            Some(&required_text("USER_SERVICE_SECRET_KEY")?),
            &[
                "change_me_user_service_secret_key",
                "change_me_user_service_encryption_key",
                "chatos_local_dev_user_service_encryption_key",
            ],
        )?;
        validate_production_secret(
            "USER_SERVICE_JWT_SECRET",
            Some(config.jwt_secret.as_str()),
            &["change_me_user_service_secret"],
        )?;
        validate_production_secret(
            "USER_SERVICE_SUPER_ADMIN_PASSWORD",
            Some(config.super_admin_password.as_str()),
            &["admin123456", "ChatOS-Local-Admin-2026!"],
        )?;
        validate_production_secret(
            "USER_SERVICE_MEMORY_ENGINE_INTERNAL_API_SECRET",
            config.memory_engine_internal_api_secret.as_deref(),
            &[
                DEFAULT_MEMORY_ENGINE_OPERATOR_TOKEN,
                "change_me_user_service_memory_engine_secret",
            ],
        )?;
        if config.harness_provisioning_enabled
            && config
                .harness_base_url
                .as_deref()
                .map(str::trim)
                .is_none_or(str::is_empty)
        {
            return Err(
                "USER_SERVICE_HARNESS_BASE_URL is required when USER_SERVICE_HARNESS_PROVISIONING_ENABLED is true"
                    .to_string(),
            );
        }

        Ok(config)
    }

    pub fn bind_addr(&self) -> SocketAddr {
        SocketAddr::new(self.host, self.port)
    }
}

fn validate_login_throttle_config(config: &AppConfig) -> Result<(), String> {
    if config.login_max_failed_attempts < 0 {
        return Err("USER_SERVICE_LOGIN_MAX_FAILED_ATTEMPTS must be >= 0".to_string());
    }
    if config.login_failure_window_seconds < 1 {
        return Err("USER_SERVICE_LOGIN_FAILURE_WINDOW_SECONDS must be >= 1".to_string());
    }
    if config.login_lockout_seconds < 1 {
        return Err("USER_SERVICE_LOGIN_LOCKOUT_SECONDS must be >= 1".to_string());
    }
    Ok(())
}

fn validate_wechat_mini_program_config(config: &AppConfig) -> Result<(), String> {
    if !matches!(
        config.wechat_mini_program_env_version.as_str(),
        "release" | "trial" | "develop"
    ) {
        return Err(
            "USER_SERVICE_WECHAT_MINI_PROGRAM_ENV_VERSION must be release, trial, or develop"
                .to_string(),
        );
    }
    let configured = [
        config.wechat_mini_program_app_id.as_deref(),
        config.wechat_mini_program_app_secret.as_deref(),
        config.wechat_mini_program_identity_hash_secret.as_deref(),
    ];
    let configured_count = configured.iter().filter(|value| value.is_some()).count();
    if configured_count != 0 && configured_count != configured.len() {
        return Err(
            "WeChat Mini Program requires APP_ID, APP_SECRET, and IDENTITY_HASH_SECRET together"
                .to_string(),
        );
    }
    if configured_count == configured.len() {
        require_http_endpoint(
            "USER_SERVICE_WECHAT_MINI_PROGRAM_API_BASE_URL",
            config.wechat_mini_program_api_base_url.as_str(),
        )?;
        validate_production_secret(
            "USER_SERVICE_WECHAT_MINI_PROGRAM_APP_SECRET",
            config.wechat_mini_program_app_secret.as_deref(),
            &["change_me_wechat_mini_program_secret"],
        )?;
        validate_production_secret(
            "USER_SERVICE_WECHAT_MINI_PROGRAM_IDENTITY_HASH_SECRET",
            config.wechat_mini_program_identity_hash_secret.as_deref(),
            &["change_me_wechat_identity_hash_secret"],
        )?;
    }
    Ok(())
}

pub fn load_user_service_dotenv() {
    chatos_service_runtime::load_service_dotenv(std::path::Path::new(env!("CARGO_MANIFEST_DIR")));
}

fn required_text(key: &str) -> Result<String, String> {
    read_env(key).ok_or_else(|| format!("{key} is required"))
}

fn optional_text(key: &str) -> Option<String> {
    read_env(key)
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

fn required_i64(key: &str) -> Result<i64, String> {
    required_text(key)?
        .parse()
        .map_err(|err| format!("invalid {key}: {err}"))
}

fn required_u16(key: &str) -> Result<u16, String> {
    required_text(key)?
        .parse()
        .map_err(|err| format!("invalid {key}: {err}"))
}

fn optional_usize(key: &str) -> Result<Option<usize>, String> {
    optional_text(key)
        .map(|value| value.parse().map_err(|err| format!("invalid {key}: {err}")))
        .transpose()
}

fn require_http_endpoint(key: &str, value: &str) -> Result<(), String> {
    let parsed = reqwest::Url::parse(value).map_err(|err| format!("{key} is invalid: {err}"))?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(format!("{key} must use http or https"));
    }
    Ok(())
}

fn required_bool(key: &str) -> Result<bool, String> {
    parse_bool(key, required_text(key)?.as_str())
}

fn optional_bool(key: &str) -> Result<Option<bool>, String> {
    optional_text(key)
        .map(|value| parse_bool(key, value.as_str()))
        .transpose()
}

fn parse_bool(key: &str, value: &str) -> Result<bool, String> {
    match value.to_ascii_lowercase().as_str() {
        "true" | "1" | "yes" | "on" => Ok(true),
        "false" | "0" | "no" | "off" => Ok(false),
        _ => Err(format!("invalid {key}: expected true/false")),
    }
}
