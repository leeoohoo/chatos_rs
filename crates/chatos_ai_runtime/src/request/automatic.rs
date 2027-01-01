// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! A failed HTTP negotiation may change the wire format at the same origin.
//! Never retry a transport error, a successful stream or a tool execution here.
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    sync::{LazyLock, Mutex},
    time::{Duration, Instant},
};

pub(crate) enum RequestFailure {
    Rejected {
        status: u16,
        body: String,
        message: String,
    },
    Other(String),
}

impl From<String> for RequestFailure {
    fn from(value: String) -> Self {
        Self::Other(value)
    }
}

impl RequestFailure {
    /// Never replay a completed stream, transport failure or unrelated HTTP error.
    pub(crate) fn rejected_context(&self) -> bool {
        matches!(self, Self::Rejected { status: 400 | 413 | 422, body, .. }
            if crate::is_context_length_exceeded_error(body))
    }

    pub(crate) fn as_str(&self) -> &str {
        match self {
            Self::Rejected { message, .. } | Self::Other(message) => message,
        }
    }

    pub(crate) fn message(self) -> String {
        match self {
            Self::Rejected { message, .. } | Self::Other(message) => message,
        }
    }
}

type Cache = HashMap<[u8; 32], (Instant, &'static str)>;
static LEARNED: LazyLock<Mutex<Cache>> = LazyLock::new(Default::default);
const RECHECK: Duration = Duration::from_secs(30 * 60);

pub(crate) struct Route {
    key: Option<[u8; 32]>,
    pub provider: String,
    learned: Option<&'static str>,
}

impl Route {
    pub(crate) fn new(
        provider: &str,
        base: &str,
        model: &str,
        credential: &str,
        threshold: Option<usize>,
    ) -> Self {
        let provider = match provider {
            "kimi_responses" if super::providers::kimi_requires_chat(model) => "kimi_chat",
            "anthropic_messages"
                if threshold.is_some() && super::providers::claude_compaction(model) =>
            {
                "anthropic_compact"
            }
            other => other,
        };
        let key = matches!(
            provider,
            "auto_responses"
                | "gpt"
                | "openai"
                | "anthropic_compact"
                | "openai_responses"
                | "deepseek_responses"
                | "kimi_responses"
                | "glm_responses"
        )
        .then(|| {
            let mut digest = Sha256::new();
            for part in [provider, base, model, credential] {
                digest.update(part.len().to_le_bytes());
                digest.update(part.as_bytes());
            }
            digest.finalize().into()
        });
        let cached = key.and_then(|key| {
            let cache = LEARNED.lock().ok()?;
            let (at, choice) = cache.get(&key)?;
            (at.elapsed() < RECHECK).then_some(*choice)
        });
        Self {
            key,
            provider: cached.unwrap_or(provider).to_owned(),
            learned: None,
        }
    }

    pub(crate) fn remember(&mut self, response: &super::AiResponse, threshold: Option<usize>) {
        // A compatible server can accept unknown fields silently. If its actual
        // input usage crossed the trigger without a compaction item, use local
        // summaries next time. Never repeat a successful inference.
        if matches!(self.provider.as_str(), "auto_responses" | "gpt" | "openai")
            && response
                .usage
                .as_ref()
                .and_then(|usage| usage["input_tokens"].as_u64())
                .zip(threshold)
                .is_some_and(|(tokens, trigger)| tokens >= trigger as u64)
            && !response
                .response_output_items
                .iter()
                .any(|item| item["type"] == "compaction")
        {
            self.learned = Some("responses_compatible");
        }

        if let (Some(key), Some(choice)) = (self.key, self.learned) {
            if let Ok(mut cache) = LEARNED.lock() {
                cache.retain(|_, (at, _)| at.elapsed() < RECHECK);
                cache.insert(key, (Instant::now(), choice));
            }
        }
    }

    pub(crate) fn advance(&mut self, error: &RequestFailure, sent_compaction: bool) -> bool {
        let RequestFailure::Rejected { status, body, .. } = error else {
            return false;
        };
        if self.key.is_none() || !matches!(status, 400 | 404 | 405 | 422 | 501) {
            return false;
        }
        let body = body.to_lowercase();
        let has = |words: &[&str]| words.iter().any(|word| body.contains(word));
        if has(&[
            "model_not_found",
            "model not found",
            "does not exist",
            "invalid_api_key",
            "authentication_error",
            "permission",
            "insufficient_quota",
            "context_length_exceeded",
        ]) {
            return false;
        }
        let unsupported = has(&[
            "unsupported",
            "not supported",
            "not support",
            "unknown",
            "unrecognized",
            "unexpected",
            "not permitted",
            "not allowed",
            "extra_forbidden",
            "extra inputs",
            "invalid parameter",
            "invalid_parameter",
            "not implemented",
            "不支持",
            "未知参数",
        ]);
        let rejected_compaction = sent_compaction
            && unsupported
            && has(&[
                "context_management",
                "compact_threshold",
                "server-side compaction",
                "compact_20260112",
                "compact-2026-01-12",
            ]);
        let missing_endpoint = matches!(status, 404 | 405 | 501)
            || (unsupported
                && has(&[
                    "unsupported endpoint",
                    "unsupported route",
                    "unknown endpoint",
                    "unknown route",
                    "unrecognized request url",
                    "unsupported responses api",
                    "not support the responses api",
                    "not support responses",
                    "responses api is not supported",
                    "responses endpoint is not supported",
                    "responses is not supported",
                    "responses not supported",
                    "responses api not supported",
                    "/responses is not supported",
                    "不支持 responses",
                    "不支持responses",
                ]));
        let next = match self.provider.as_str() {
            "anthropic_compact" if rejected_compaction => "anthropic_messages",
            "auto_responses" | "gpt" | "openai" | "openai_responses" if rejected_compaction => {
                "responses_compatible"
            }
            "auto_responses" | "gpt" | "openai" | "openai_responses" | "responses_compatible"
                if missing_endpoint =>
            {
                "chat_compatible"
            }
            "deepseek_responses" if missing_endpoint => "deepseek_chat",
            "kimi_responses" if missing_endpoint => "kimi_chat",
            "glm_responses" if missing_endpoint => "glm_chat",
            _ => return false,
        };
        self.provider = next.into();
        self.learned = Some(next);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn never_negotiate_on_auth_quota_model_or_stream_errors() {
        for status in [401, 403, 429, 500, 502, 503] {
            let mut route = Route::new(
                "auto_responses",
                "https://example.test",
                "demo",
                "secret",
                Some(3000),
            );
            assert!(!route.advance(
                &RequestFailure::Rejected {
                    status,
                    body: "unsupported context_management".into(),
                    message: String::new()
                },
                true
            ));
        }
        let mut route = Route::new(
            "auto_responses",
            "https://example.test",
            "demo",
            "secret",
            Some(3000),
        );
        assert!(!route.advance(
            &RequestFailure::Other("status 404: /responses".into()),
            true
        ));
        for (status, body) in [
            (404, "model_not_found"),
            (404, "authentication_error"),
            (501, "insufficient_quota"),
            (400, "unsupported tool"),
            (400, "unsupported tool on /v1/responses"),
            (400, "temperature not supported by the Responses API"),
            (422, "context_length_exceeded"),
        ] {
            assert!(!route.advance(
                &RequestFailure::Rejected {
                    status,
                    body: body.into(),
                    message: String::new()
                },
                true
            ));
        }
    }

    #[test]
    fn gateway_rejections_disable_only_the_unsupported_feature() {
        for provider in ["auto_responses", "gpt", "openai", "openai_responses"] {
            for body in [
                "invalid parameter context_management",
                "context_management: extra fields not permitted",
            ] {
                let mut route = Route::new(
                    provider,
                    "https://example.test",
                    "gateway",
                    "secret",
                    Some(3000),
                );
                assert!(route.advance(
                    &RequestFailure::Rejected {
                        status: 422,
                        body: body.into(),
                        message: String::new()
                    },
                    true
                ));
                assert_eq!(route.provider, "responses_compatible");
                assert!(route.advance(
                    &RequestFailure::Rejected {
                        status: 400,
                        body: "This model does not support the Responses API".into(),
                        message: String::new()
                    },
                    false
                ));
                assert_eq!(route.provider, "chat_compatible");
            }
        }
    }

    #[test]
    fn claude_beta_requires_a_supported_model_and_active_compaction() {
        let route = |model, threshold| {
            Route::new(
                "anthropic_messages",
                "https://example.test",
                model,
                "secret",
                threshold,
            )
        };
        assert_eq!(
            route("claude-sonnet-4-6", None).provider,
            "anthropic_messages"
        );
        assert_eq!(
            route("claude-sonnet-4-5", Some(150000)).provider,
            "anthropic_messages"
        );
        assert_eq!(
            route("claude-haiku-4-5-20251001", Some(150000)).provider,
            "anthropic_compact"
        );
        let mut claude = route("claude-opus-4-6", Some(150000));
        assert!(claude.advance(
            &RequestFailure::Rejected {
                status: 400,
                body: "unsupported beta compact-2026-01-12".into(),
                message: String::new()
            },
            true
        ));
        assert_eq!(claude.provider, "anthropic_messages");
    }

    #[test]
    fn accepted_compaction_is_checked_against_actual_usage() {
        for (id, tokens, compacted, expected) in [
            ("short", 100, false, "auto_responses"),
            ("ignored", 4000, false, "responses_compatible"),
            ("supported", 4000, true, "auto_responses"),
        ] {
            let route = || {
                Route::new(
                    "auto_responses",
                    "https://example.test",
                    id,
                    "secret",
                    Some(3000),
                )
            };
            route().remember(
                &crate::AiResponse {
                    usage: Some(json!({"input_tokens":tokens})),
                    response_output_items: if compacted {
                        vec![json!({"type":"compaction"})]
                    } else {
                        vec![]
                    },
                    ..Default::default()
                },
                Some(3000),
            );
            assert_eq!(route().provider, expected);
        }
    }
}
