// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Private, one-request pipe used by the macOS Agent and Worker. The first
//! record contains credentials, the remainder is a credential-free request.
use chatos_ai_runtime::{
    AiRuntime, AiRuntimeOptions, AiSingleStepOutcome, AiSingleStepRequest, ModelRuntimeConfig,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    io::{self, BufRead, Read, Write},
    sync::Arc,
    time::Duration,
};

#[derive(Deserialize)]
struct Config {
    provider: String,
    base_url: String,
    api_key: String,
    revision: String,
    window: usize,
    reserve: usize,
    estimator: String,
    threshold: Option<usize>,
    thinking: Option<String>,
    timeout_ms: u64,
    #[serde(default)]
    tool_deltas: bool,
}
fn emit(event: Value) {
    let mut out = io::stdout().lock();
    let _ = writeln!(out, "{event}");
    let _ = out.flush();
}
pub async fn serve() {
    let result = run()
        .await
        .unwrap_or_else(|_| json!({"error":"invalid_request"}));
    emit(result);
}
async fn run() -> Result<Value, Box<dyn std::error::Error>> {
    let (conf, body): (Config, Value) = {
        let mut input = io::stdin().lock();
        let mut first = String::new();
        (&mut input).take(65536).read_line(&mut first)?;
        (
            serde_json::from_str(&first)?,
            serde_json::from_reader(input.take(128 * 1024 * 1024))?,
        )
    };
    let model = body["model"].as_str().ok_or("model")?;
    let mut cfg =
        ModelRuntimeConfig::openai_compatible(conf.base_url, conf.api_key, model, conf.provider);
    cfg.provider_managed_limits = true;
    cfg.context_window_tokens = conf.window;
    cfg.output_reserve_tokens = conf.reserve;
    cfg.model_capability_revision = conf.revision;
    cfg.protocol_overhead_estimator_id = conf.estimator;
    cfg.responses_compaction_threshold = conf.threshold;
    cfg.max_output_tokens = body["max_output_tokens"].as_i64();
    cfg.temperature = body["temperature"].as_f64();
    cfg.thinking_level = conf.thinking;
    cfg.prompt_cache_key = body["prompt_cache_key"].as_str().map(str::to_owned);
    cfg.validate_model_capability()?;
    let streaming = body["stream"] == true;
    let mut options = AiRuntimeOptions::default();
    if streaming {
        options.callbacks.on_model_transport_phase = Some(Arc::new(|event| {
            if event["phase"] == "response_headers" {
                emit(json!({"headers":true}));
            }
        }));
        options.callbacks.on_model_stream_activity = Some(Arc::new(|bytes| {
            emit(json!({"activity":true,"bytes":bytes}));
        }));
        if conf.tool_deltas {
            options.callbacks.on_model_tool_delta = Some(Arc::new(|delta| {
                emit(json!({"tool_delta": delta}));
            }));
        }
        options.callbacks.on_chunk = Some(Arc::new(|text| emit(json!({"delta":text}))));
    }
    let request = cfg.to_model_request(
        body["input"].clone(),
        body["tools"].as_array().cloned().unwrap_or_default(),
    );
    let mut step = AiSingleStepRequest::new(request, options);
    // Swift owns the absolute run deadline. A stream can take longer than
    // timeout_ms as long as reads and parsed SSE events keep progressing.
    let timeout = Duration::from_millis(conf.timeout_ms);
    let runtime = AiRuntime::default().with_request_read_timeout(timeout);
    let execute = async {
        loop {
            let outcome = runtime.execute_once(step.clone()).await?;
            if let AiSingleStepOutcome::Retry {
                retry_input_items: Some(items),
                next_model_attempt,
                backoff_ms,
                ..
            } = outcome
            {
                step.model_request.input = Value::Array(items);
                step.model_attempt = next_model_attempt;
                tokio::time::sleep(Duration::from_millis(backoff_ms)).await;
            } else {
                return Ok::<_, String>(outcome);
            }
        }
    };
    let result = if streaming {
        execute.await
    } else {
        match tokio::time::timeout(timeout, execute).await {
            Ok(result) => result,
            Err(_) => return Ok(json!({"error":"timeout"})),
        }
    };
    let response = match result {
        Ok(
            AiSingleStepOutcome::Final(response)
            | AiSingleStepOutcome::ToolCommand { response, .. },
        ) => response,
        // Only forward the policy category. Raw provider errors can contain private data.
        Ok(AiSingleStepOutcome::Retry { ref error, .. })
            if chatos_ai_runtime::error_policy::is_ai_request_timeout_error(error) =>
        {
            return Ok(json!({"error":"timeout"}))
        }
        Ok(AiSingleStepOutcome::Retry {
            retry_kind, error, ..
        }) => {
            let mut response = json!({"error":"retryable","retry_kind":retry_kind});
            if let Some(ms) = chatos_ai_runtime::error_policy::retry_after_hint_ms(&error) {
                response["retry_after_ms"] = ms.into();
            }
            return Ok(response);
        }
        Ok(AiSingleStepOutcome::Failed { error }) => {
            use chatos_ai_runtime::error_policy::{permanent_provider_error, ProviderRejection};
            let category = match permanent_provider_error(&error) {
                Some(ProviderRejection::Quota) => "insufficient_quota",
                Some(ProviderRejection::Authentication) => "authentication_error",
                None if chatos_ai_runtime::is_context_length_exceeded_error(&error) => {
                    "context_overflow"
                }
                None => "model_request_failed",
            };
            return Ok(json!({"error":category}));
        }
        _ => return Ok(json!({"error":"model_request_failed"})),
    };
    let mut output = response.response_output_items;
    if response
        .usage
        .as_ref()
        .and_then(|u| u.get("compaction_usage"))
        .is_some_and(|usage| usage["skipped"] != true)
    {
        output.insert(
            0,
            json!({"type":"chatos_compacted_input","items":response.request_input_items}),
        );
    }
    Ok(
        json!({"id":response.response_id.unwrap_or_else(||uuid::Uuid::new_v4().to_string()),
        "output":output,"status":"completed","usage":response.usage}),
    )
}

pub async fn discover() {
    use chatos_ai_runtime::device_models;
    #[derive(Deserialize)]
    struct Input {
        provider: String,
        base_url: String,
        api_key: String,
    }
    let Ok(input) = serde_json::from_reader::<_, Input>(io::stdin().lock().take(128 * 1024)) else {
        return emit(json!({"error":"invalid_request"}));
    };
    let Ok(provider) = device_models::connection(&input.provider, &input.base_url) else {
        return emit(json!({"error":"invalid_endpoint"}));
    };
    let Ok(base) = device_models::api_base(&provider, &input.base_url) else {
        return emit(json!({"error":"invalid_endpoint"}));
    };
    match device_models::discover(&provider, &base, &input.api_key).await {
        Ok(models) => emit(json!({"provider":provider,"baseURL":base,"models":models})),
        Err(error) => emit(json!({"error":error})),
    }
}
