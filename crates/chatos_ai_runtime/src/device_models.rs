// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Desktop discovery goes directly to a locally entered endpoint. Never consume
//! provider-supplied URLs, credentials, templates or executable configuration.
use chatos_service_runtime::{
    http_body::read_response_bytes_limited,
    model_transport::{ModelTransport, WireProtocol},
};
use reqwest::Url;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{collections::HashSet, time::Duration};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceModel {
    pub model: String,
    // New keys deliberately ignore legacy synthesized window/reserve values.
    // A missing field is unknown, even for familiar model names.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reported_input_tokens: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reported_max_output_tokens: Option<i64>,
}

pub fn endpoint(base: &str) -> Result<Url, String> {
    let mut url = Url::parse(base).map_err(|_| "invalid_endpoint")?;
    let local = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "[::1]"));
    if !(url.scheme() == "https" || (url.scheme() == "http" && local))
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || base.contains('\\')
        || base.chars().any(char::is_control)
    {
        return Err("invalid_endpoint".into());
    }
    let path = format!("{}/models", url.path().trim_end_matches('/'));
    url.set_path(&path);
    Ok(url)
}

/// Many dashboards give the user a bare origin. Preserve explicit prefixes,
/// including reverse-proxy paths, and never change the credential's origin.
pub fn api_base(provider: &str, base: &str) -> Result<String, String> {
    let checked = endpoint(base)?;
    let base = base.trim_end_matches('/');
    if checked.path() != "/models" {
        return Ok(base.to_owned());
    }
    let path = match connection(provider, base)?.as_str() {
        "gemini_generate_content" => "/v1beta",
        "glm_chat" | "glm_responses" if checked.host_str() == Some("open.bigmodel.cn") => {
            "/api/paas/v4"
        }
        "glm_chat" | "glm_responses" if checked.host_str() == Some("api.z.ai") => "/api/paas/v4",
        "deepseek_chat" | "deepseek_responses"
            if checked.host_str() == Some("api.deepseek.com") =>
        {
            ""
        }
        _ => "/v1",
    };
    Ok(format!("{base}{path}"))
}

pub fn connection(provider: &str, base: &str) -> Result<String, String> {
    let url = endpoint(base)?;
    // Explicit presets always win. For automatic connections use only a known
    // first-party hostname, never a substring of a user-supplied URL.
    Ok(if provider == "auto" {
        match url.host_str().unwrap_or_default() {
            "api.anthropic.com" => "anthropic_messages",
            "generativelanguage.googleapis.com" => "gemini_generate_content",
            "api.deepseek.com" => "deepseek_responses",
            "api.moonshot.cn" | "api.moonshot.ai" => "kimi_responses",
            "open.bigmodel.cn" | "api.z.ai" => "glm_responses",
            "api.openai.com" => "openai_responses",
            _ => "auto_responses",
        }
    } else {
        provider
    }
    .to_owned())
}

/// Keep the original provider key in the credential binding. Older automatic
/// connections used the Chat preset even when the gateway supported Responses.
pub fn inference_connection<'a>(saved: &'a str, base: &str) -> &'a str {
    match saved {
        "chat_compatible" | "responses_compatible" | "openai_compatible" => {
            match endpoint(base).ok().as_ref().and_then(Url::host_str) {
                Some("api.openai.com") => "openai_responses",
                Some("api.deepseek.com") => "deepseek_responses",
                Some("api.moonshot.cn" | "api.moonshot.ai") => "kimi_responses",
                Some("open.bigmodel.cn" | "api.z.ai") => "glm_responses",
                _ => "auto_responses",
            }
        }
        "deepseek_chat" => "deepseek_responses",
        "kimi_chat" => "kimi_responses",
        "glm_chat" => "glm_responses",
        _ => saved,
    }
}

fn catalog_model(name: &str, item: &Value) -> DeviceModel {
    let positive = |v: &Value| v.as_i64().filter(|n| *n > 0);
    let reported_input_tokens = [
        "max_input_tokens",
        "inputTokenLimit",
        "context_length",
        "context_window",
        "context_window_tokens",
        "max_context_length",
    ]
    .iter()
    .find_map(|key| positive(&item[*key]));
    let reported_max_output_tokens = positive(&item["outputTokenLimit"])
        .or_else(|| positive(&item["max_output_tokens"]))
        .or_else(|| positive(&item["max_tokens"]))
        .or_else(|| positive(&item["top_provider"]["max_completion_tokens"]));
    DeviceModel {
        model: name.to_owned(),
        reported_input_tokens,
        reported_max_output_tokens,
    }
}

fn page(
    protocol: WireProtocol,
    body: &Value,
    key: &str,
    out: &mut Vec<DeviceModel>,
) -> Result<Option<(&'static str, String)>, String> {
    let gemini = protocol == WireProtocol::GeminiGenerateContent;
    let items = if gemini {
        body["models"].as_array()
    } else {
        body.get("data")
            .and_then(Value::as_array)
            .or_else(|| body.as_array())
    }
    .ok_or("invalid_catalog")?;
    for item in items {
        if gemini
            && !item["supportedGenerationMethods"]
                .as_array()
                .is_some_and(|methods| methods.iter().any(|v| v == "generateContent"))
        {
            continue;
        }
        let Some(name) = (if gemini {
            item["name"]
                .as_str()
                .and_then(|v| v.strip_prefix("models/"))
        } else {
            item.get("id")
                .and_then(Value::as_str)
                .or_else(|| item.as_str())
        }) else {
            continue;
        };
        let name = name.trim();
        let lower = name.to_ascii_lowercase();
        if name.is_empty()
            || name.len() > 256
            || name.chars().any(char::is_control)
            || name.contains(key)
            || matches!(lower.as_str(), "codex-auto-review" | "gpt-5.3-codex-spark")
            || [
                "embedding",
                "rerank",
                "whisper",
                "moderation",
                "text-to-speech",
                "tts-",
                "transcribe",
                "realtime",
                "audio-preview",
            ]
            .iter()
            .any(|s| lower.contains(s))
            || out.iter().any(|m| m.model == name)
        {
            continue;
        }
        if out.len() >= 1024 {
            return Err("catalog_too_large".into());
        }
        out.push(catalog_model(name, item));
    }
    let next = match protocol {
        WireProtocol::GeminiGenerateContent => body["nextPageToken"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(|s| ("pageToken", s.to_owned())),
        WireProtocol::AnthropicMessages if body["has_more"] == true => Some((
            "after_id",
            body["last_id"]
                .as_str()
                .filter(|s| !s.is_empty())
                .ok_or("invalid_catalog")?
                .to_owned(),
        )),
        _ => None,
    };
    Ok(next)
}

pub async fn discover(provider: &str, base: &str, key: &str) -> Result<Vec<DeviceModel>, String> {
    let key = key.trim();
    if key.is_empty() || key.chars().any(char::is_control) {
        return Err("invalid_key".into());
    }
    let saved = connection(provider, base)?;
    let provider = inference_connection(&saved, base);
    let transport = ModelTransport::resolve(provider);
    let base = api_base(provider, base)?;
    let endpoint = if transport.vendor == "glm" {
        endpoint(crate::request::glm_base(&base, false))?
    } else {
        endpoint(&base)?
    };
    let client = reqwest::Client::builder()
        .timeout(Duration::from_millis(
            chatos_device_policy::bundled()?
                .model_catalog
                .request_timeout_ms,
        ))
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(|_| "client_unavailable")?;
    let mut out = Vec::new();
    let mut url = endpoint.clone();
    let mut seen = HashSet::new();
    let mut remaining = 8 * 1024 * 1024;
    for _ in 0..32 {
        let response = transport
            .authenticate(client.get(url), key)
            .send()
            .await
            .map_err(|_| "connection_failed")?;
        if !response.status().is_success() {
            return Err(format!("http_{}", response.status().as_u16()));
        }
        let bytes = read_response_bytes_limited(response, remaining)
            .await
            .map_err(|_| "invalid_catalog")?;
        remaining = remaining.saturating_sub(bytes.len());
        let data: Value = serde_json::from_slice(&bytes).map_err(|_| "invalid_catalog")?;
        let Some((param, cursor)) = page(transport.protocol, &data, key, &mut out)? else {
            if out.is_empty() {
                return Err("no_supported_models".into());
            }
            return Ok(out);
        };
        if cursor.len() > 4096 || !seen.insert(cursor.clone()) {
            return Err("invalid_catalog".into());
        }
        url = endpoint.clone();
        url.query_pairs_mut().append_pair(param, &cursor);
    }
    Err("invalid_catalog".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn discovery_keeps_generation_models_for_the_studio() {
        let mut models = vec![];
        page(
            WireProtocol::Responses,
            &json!({"data":["gpt-image-2", "MiniMax-H3", "gpt-5", "embedding-1", "gpt-image-2"]}),
            "dummy-key",
            &mut models,
        )
        .unwrap();
        assert_eq!(
            models.iter().map(|m| m.model.as_str()).collect::<Vec<_>>(),
            ["gpt-image-2", "MiniMax-H3", "gpt-5"]
        );
    }

    #[test]
    fn old_budgets_and_familiar_names_do_not_create_limits() {
        for id in ["gpt-6.1-sol", "gpt-6-luna", "custom"] {
            let old: DeviceModel = serde_json::from_value(json!({
                "model":id, "contextWindowTokens":32768, "outputReserveTokens":4096
            }))
            .unwrap();
            assert_eq!(old, catalog_model(id, &json!({"id":id})));
            assert_eq!(serde_json::to_value(old).unwrap(), json!({"model":id}));
        }
    }

    #[test]
    fn declared_limits_and_id_only_catalogs() {
        let mut models = vec![];
        page(WireProtocol::Responses,&json!({"data":[{"id":"a","context_length":16000,"max_output_tokens":1000},{"id":"b"},{"id":"b"},{"id":"embedding-test"}]}),"dummy-key",&mut models).unwrap();
        assert_eq!(models.len(), 2);
        assert_eq!(
            (
                models[0].reported_input_tokens,
                models[0].reported_max_output_tokens
            ),
            (Some(16000), Some(1000))
        );
        assert_eq!(
            (
                models[1].reported_input_tokens,
                models[1].reported_max_output_tokens
            ),
            (None, None)
        );
        let next=page(WireProtocol::GeminiGenerateContent,&json!({"models":[{"name":"models/c","inputTokenLimit":65536,"supportedGenerationMethods":["generateContent"]}],"nextPageToken":"next"}),"dummy-key",&mut models).unwrap();
        assert_eq!(next, Some(("pageToken", "next".into())));
        assert_eq!(models[2].model, "c");
        assert_eq!(models[2].reported_input_tokens, Some(65536));
        page(
            WireProtocol::Responses,
            &json!({"data":[
                {"id":"small","context_length":1024},
                {"id":"large","context_length":4_000_000}
            ]}),
            "dummy-key",
            &mut models,
        )
        .unwrap();
        assert_eq!(models[3].reported_input_tokens, Some(1024));
        assert_eq!(models[4].reported_input_tokens, Some(4_000_000));
        page(WireProtocol::AnthropicMessages, &json!({"data":[{"id":"claude-sonnet-4-6","max_input_tokens":200000,"max_tokens":4096}]}), "dummy-key", &mut models).unwrap();
        assert_eq!(
            (
                models[5].reported_input_tokens,
                models[5].reported_max_output_tokens
            ),
            (Some(200000), Some(4096))
        );
        assert!(endpoint("https://host/api?key=x").is_err());
        assert!(endpoint("http://example.org").is_err());
        assert_eq!(
            api_base("auto", "https://example.org/").unwrap(),
            "https://example.org/v1"
        );
        assert_eq!(
            api_base("gpt", "https://example.org/v1").unwrap(),
            "https://example.org/v1"
        );
        assert_eq!(
            api_base("auto", "https://example.org/proxy/").unwrap(),
            "https://example.org/proxy"
        );
        assert_eq!(
            connection("auto", "https://api.anthropic.com/v1").unwrap(),
            "anthropic_messages"
        );
        assert_eq!(
            connection("auto", "https://api.anthropic.com.evil.example/v1").unwrap(),
            "auto_responses"
        );
        for (base, expected) in [
            ("https://api.openai.com/v1", "openai_responses"),
            ("https://api.deepseek.com", "deepseek_responses"),
            ("https://api.moonshot.cn/v1", "kimi_responses"),
            ("https://api.z.ai/api/paas/v4", "glm_responses"),
            (
                "https://generativelanguage.googleapis.com/v1beta",
                "gemini_generate_content",
            ),
            ("https://gateway.example/v1", "auto_responses"),
        ] {
            assert_eq!(connection("auto", base).unwrap(), expected);
            if expected.ends_with("_responses") {
                assert_eq!(inference_connection("chat_compatible", base), expected);
                assert_eq!(inference_connection("responses_compatible", base), expected);
            }
        }
    }
    #[tokio::test]
    async fn discovery_uses_direct_authenticated_request_and_rejects_redirects() {
        use axum::{http::HeaderMap, response::Redirect, routing::get, Json, Router};
        let app = Router::new()
            .route(
                "/v1/models",
                get(|headers: HeaderMap| async move {
                    assert_eq!(headers["authorization"], "Bearer demo-secret");
                    Json(json!({"data":[{"id":"ok"},{"id":"demo-secret"}]}))
                }),
            )
            .route(
                "/v2/models",
                get(|| async { Redirect::temporary("/v1/models") }),
            );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let models = discover("auto", &format!("{base}/v1"), "demo-secret")
            .await
            .unwrap();
        assert_eq!(models.len(), 1);
        assert_eq!(models[0].model, "ok");
        assert_eq!(
            discover("auto", &format!("{base}/v2"), "demo-secret")
                .await
                .unwrap_err(),
            "http_307"
        );
        server.abort();
    }
}
