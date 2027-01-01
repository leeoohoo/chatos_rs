// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::Value;

use crate::error_policy::{classify_transient_retry, TransientRetryAction};
use crate::tool_call::tool_calls_value_has_items;
use crate::traits::{ModelRequest, DEFAULT_MODEL_REQUEST_MAX_RETRIES};
use crate::{RuntimeFinalResponseAction, RuntimeFinalResponseContext};

use super::input_items::{input_item_count, json_value_size_bytes};
use super::model_request::dispatch_model_request;
use super::{
    prepare_iteration_request, runtime_result_from_response, AiRuntime, AiRuntimeOptions,
    AiRuntimeResult,
};

#[derive(Clone)]
pub struct AiSingleStepRequest {
    pub model_request: ModelRequest,
    pub runtime_options: AiRuntimeOptions,
    pub iteration: usize,
    pub reason: String,
    pub model_attempt: usize,
    pub force_identity_encoding: bool,
}

impl AiSingleStepRequest {
    pub fn new(model_request: ModelRequest, runtime_options: AiRuntimeOptions) -> Self {
        Self {
            model_request,
            runtime_options,
            iteration: 1,
            reason: "initial".to_string(),
            model_attempt: 1,
            force_identity_encoding: false,
        }
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.iteration == 0 {
            return Err("single model step iteration must be greater than zero".to_string());
        }
        if self.model_attempt == 0 {
            return Err("single model step attempt must be greater than zero".to_string());
        }
        if self.reason.trim().is_empty() {
            return Err("single model step reason must not be empty".to_string());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub enum AiSingleStepOutcome {
    Final(AiRuntimeResult),
    ToolCommand {
        response: AiRuntimeResult,
        tool_calls: Value,
    },
    Continue {
        response: AiRuntimeResult,
        input_items: Vec<Value>,
        reason: String,
    },
    Retry {
        /// Compacted input only. Persist with the same run and step, never in diagnostics.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        retry_input_items: Option<Vec<Value>>,
        error: String,
        retry_kind: String,
        next_model_attempt: usize,
        backoff_ms: u64,
    },
    Failed {
        error: String,
    },
    Cancelled,
}

pub(super) async fn execute_once<E, F>(
    runtime: &AiRuntime,
    request: AiSingleStepRequest,
    before_dispatch: impl FnOnce() -> F,
) -> Result<AiSingleStepOutcome, E>
where
    E: From<String>,
    F: std::future::Future<Output = Result<(), E>>,
{
    request.validate()?;
    if request.runtime_options.is_aborted() {
        return Ok(AiSingleStepOutcome::Cancelled);
    }
    if request.iteration > runtime.max_iterations {
        return Ok(AiSingleStepOutcome::Failed {
            error: "达到最大迭代次数".to_string(),
        });
    }

    let AiSingleStepRequest {
        mut model_request,
        runtime_options,
        iteration,
        reason,
        model_attempt,
        force_identity_encoding,
    } = request;
    model_request.supports_responses = true;
    model_request.previous_response_id = None;
    let (mut iteration_request, lifecycle_before) =
        prepare_iteration_request(&model_request, &runtime_options, iteration, reason.as_str())
            .await?;
    iteration_request.previous_response_id = None;
    before_dispatch().await?;
    let mut route = crate::request::automatic::Route::new(
        &iteration_request.provider,
        &iteration_request.base_url,
        &iteration_request.model,
        &iteration_request.api_key,
        iteration_request.responses_compaction_threshold,
    );
    let mut compaction_usage = None;
    let response = loop {
        iteration_request.provider.clone_from(&route.provider);
        // An upstream rejection may switch compaction to ChatOS on this very
        // request. Preserve a completed summary across subsequent wire changes.
        if compaction_usage.is_none() {
            compaction_usage = match super::compaction::prepare(
                &runtime.request_handler,
                &mut iteration_request,
                &runtime_options,
                false,
            )
            .await
            {
                _ if runtime_options.is_aborted() => return Ok(AiSingleStepOutcome::Cancelled),
                Ok(usage) => usage,
                Err(error) => return Ok(retry_or_fail(error, &iteration_request, model_attempt)),
            };
        }
        let result = dispatch_model_request(
            &runtime.request_handler,
            &iteration_request,
            &runtime_options,
            iteration,
            reason.as_str(),
            input_item_count(&iteration_request.input),
            json_value_size_bytes(&iteration_request.input),
            iteration_request.tools.len(),
            model_attempt,
            lifecycle_before.stream_output,
            true,
            force_identity_encoding,
        )
        .await;
        match result {
            Ok(response) => {
                route.remember(&response, iteration_request.responses_compaction_threshold);
                break Ok(response);
            }
            Err(_) if runtime_options.is_aborted() => return Ok(AiSingleStepOutcome::Cancelled),
            Err(error)
                if iteration_request.provider_managed_limits
                    && compaction_usage.is_none()
                    && error.rejected_context() =>
            {
                // Retry the rejected inference once, and only with a complete,
                // smaller history. No tool is invoked or replayed here.
                match super::compaction::prepare(
                    &runtime.request_handler,
                    &mut iteration_request,
                    &runtime_options,
                    true,
                )
                .await
                {
                    _ if runtime_options.is_aborted() => return Ok(AiSingleStepOutcome::Cancelled),
                    Ok(Some(usage)) if usage["skipped"] != true => {
                        compaction_usage = Some(usage);
                        continue;
                    }
                    _ => break Err(error.message()),
                }
            }
            Err(error)
                if route.advance(
                    &error,
                    iteration_request.responses_compaction_threshold.is_some(),
                ) =>
            {
                continue
            }
            Err(error) => break Err(error.message()),
        }
    };
    // Checkpoint the effective history, never the discarded prefix.
    let request_input_items = crate::turn::input_value_to_items(iteration_request.input.clone());
    let response = match response {
        Ok(mut response) => {
            if let Some(usage) = compaction_usage {
                super::compaction::include_usage(&mut response, usage);
            }
            response
        }
        Err(error) => {
            let mut outcome = retry_or_fail(error, &iteration_request, model_attempt);
            if let (
                AiSingleStepOutcome::Retry {
                    retry_input_items, ..
                },
                Some(usage),
            ) = (&mut outcome, compaction_usage)
            {
                let mut input = request_input_items;
                if let Some(summary) = input
                    .iter_mut()
                    .find(|v| v.pointer("/_meta/chatos_compaction") == Some(&Value::Bool(true)))
                {
                    summary["_meta"]["pending_usage"] = usage;
                    *retry_input_items = Some(input);
                }
            }
            return Ok(outcome);
        }
    };
    if runtime_options.is_aborted() {
        return Ok(AiSingleStepOutcome::Cancelled);
    }

    if let Some(tool_calls) = response
        .tool_calls
        .clone()
        .filter(|value| tool_calls_value_has_items(Some(value)))
    {
        runtime
            .save_assistant_record(
                &runtime_options,
                &response,
                Some(tool_calls.clone()),
                Some("tool_calls".to_string()),
                None,
            )
            .await?;
        let mut response = runtime_result_from_response(response);
        response.request_input_items = request_input_items;
        return Ok(AiSingleStepOutcome::ToolCommand {
            response,
            tool_calls,
        });
    }

    if response.content.trim().is_empty() {
        // A cloud-agent continuation is persisted and executed by a later queue
        // delivery, so the in-process guard used by `run_turn` cannot protect
        // this path.  Treat a second consecutive empty final response as a
        // terminal provider failure instead of creating an unbounded chain of
        // `empty_final_response_followup` events.
        if reason == "empty_final_response_followup" {
            return Ok(AiSingleStepOutcome::Failed {
                error: "模型在补充追问后仍返回空结果，已停止任务以避免无限重试".to_string(),
            });
        }
        let mut response = runtime_result_from_response(response);
        response.request_input_items = request_input_items;
        return Ok(AiSingleStepOutcome::Continue {
            response,
            input_items: vec![super::input_items::empty_final_response_followup_item()],
            reason: "empty_final_response_followup".to_string(),
        });
    }

    finish_final_response(
        runtime,
        response,
        &runtime_options,
        iteration,
        reason,
        request_input_items,
    )
    .await
    .map_err(E::from)
}

async fn finish_final_response(
    runtime: &AiRuntime,
    mut response: crate::request::AiResponse,
    runtime_options: &AiRuntimeOptions,
    iteration: usize,
    reason: String,
    request_input_items: Vec<Value>,
) -> Result<AiSingleStepOutcome, String> {
    if let Some(hook) = &runtime_options.lifecycle_hook {
        match hook
            .after_final_response(RuntimeFinalResponseContext {
                conversation_id: runtime_options.conversation_id.clone(),
                conversation_turn_id: runtime_options.conversation_turn_id.clone(),
                iteration,
                reason: reason.clone(),
                response: response.clone(),
            })
            .await?
        {
            RuntimeFinalResponseAction::Accept => {}
            RuntimeFinalResponseAction::Replace(replacement) => response = *replacement,
            RuntimeFinalResponseAction::Continue {
                input_items,
                reason,
            } => {
                let mut response = runtime_result_from_response(response);
                response.request_input_items = request_input_items;
                return Ok(AiSingleStepOutcome::Continue {
                    response,
                    input_items,
                    reason: normalized_reason(reason, "lifecycle_followup"),
                });
            }
            RuntimeFinalResponseAction::ContinueReplacingResponse {
                response: replacement,
                input_items,
                reason,
            } => {
                let mut response = runtime_result_from_response(*replacement);
                response.request_input_items = request_input_items;
                return Ok(AiSingleStepOutcome::Continue {
                    response,
                    input_items,
                    reason: normalized_reason(reason, "lifecycle_sanitized_followup"),
                });
            }
        }
    }
    let lifecycle_metadata = if let Some(hook) = &runtime_options.lifecycle_hook {
        hook.final_response_metadata(RuntimeFinalResponseContext {
            conversation_id: runtime_options.conversation_id.clone(),
            conversation_turn_id: runtime_options.conversation_turn_id.clone(),
            iteration,
            reason,
            response: response.clone(),
        })
        .await?
    } else {
        None
    };
    runtime
        .save_assistant_record(
            runtime_options,
            &response,
            response.tool_calls.clone(),
            None,
            lifecycle_metadata,
        )
        .await?;
    let mut result = runtime_result_from_response(response);
    result.request_input_items = request_input_items;
    Ok(AiSingleStepOutcome::Final(result))
}

fn retry_or_fail(
    error: String,
    request: &ModelRequest,
    model_attempt: usize,
) -> AiSingleStepOutcome {
    if error.starts_with("Chat output interrupted after streaming began:")
        || error.starts_with("Native output interrupted after streaming began:")
    {
        return AiSingleStepOutcome::Failed { error };
    }
    let completed_retries = model_attempt.saturating_sub(1);
    let max_retries = request
        .max_transient_retries
        .unwrap_or(DEFAULT_MODEL_REQUEST_MAX_RETRIES);
    match classify_transient_retry(error.as_str(), completed_retries, max_retries) {
        Some(TransientRetryAction::Retry {
            retry_kind,
            next_retry_count,
            backoff_ms,
        }) => AiSingleStepOutcome::Retry {
            retry_input_items: None,
            error: error.clone(),
            retry_kind: retry_kind.to_string(),
            next_model_attempt: next_retry_count.saturating_add(1),
            backoff_ms,
        },
        Some(TransientRetryAction::Exhausted { error_message }) => AiSingleStepOutcome::Failed {
            error: error_message,
        },
        None => AiSingleStepOutcome::Failed { error },
    }
}

fn normalized_reason(reason: String, fallback: &str) -> String {
    let reason = reason.trim();
    if reason.is_empty() {
        fallback.to_string()
    } else {
        reason.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retry_is_returned_as_data_instead_of_sleeping_or_looping() {
        let request = ModelRequest::openai_compatible(
            "http://127.0.0.1:1",
            "test",
            "test",
            "openai",
            Value::Array(Vec::new()),
        )
        .with_max_transient_retries(Some(3));
        let outcome = retry_or_fail(
            "connection reset before message completed".to_string(),
            &request,
            1,
        );
        match outcome {
            AiSingleStepOutcome::Retry {
                next_model_attempt,
                backoff_ms,
                ..
            } => {
                assert_eq!(next_model_attempt, 2);
                assert!(backoff_ms > 0);
            }
            other => panic!("expected retry continuation, got {other:?}"),
        }
    }

    #[test]
    fn gateway_failure_only_retries_the_inference_within_its_budget() {
        let request = ModelRequest::openai_compatible(
            "http://127.0.0.1:1",
            "test",
            "test",
            "openai",
            Value::Array(Vec::new()),
        )
        .with_max_transient_retries(Some(1));
        let error = r#"status 520 <unknown status code> [provider_request_id=unavailable]: {"error":{"message":"\u003chtml"}}"#;
        assert!(matches!(
            retry_or_fail(error.into(), &request, 1),
            AiSingleStepOutcome::Retry {
                next_model_attempt: 2,
                ..
            }
        ));
        assert!(matches!(retry_or_fail(error.into(), &request, 2),
            AiSingleStepOutcome::Failed { error } if error.contains("HTTP 520") && !error.contains("html")));
        for terminal in [
            "status 5200",
            "status 401: status 520",
            "Chat output interrupted after streaming began: status 520",
        ] {
            assert!(matches!(
                retry_or_fail(terminal.into(), &request, 1),
                AiSingleStepOutcome::Failed { .. }
            ));
        }
        let disabled = request.with_max_transient_retries(Some(0));
        assert!(matches!(retry_or_fail("status=520".into(), &disabled, 1),
            AiSingleStepOutcome::Failed { error } if error.contains("HTTP 520") && !error.contains("已自动重试")));
    }

    #[test]
    fn request_identity_rejects_zero_attempts() {
        let mut request = AiSingleStepRequest::new(
            ModelRequest::openai_compatible(
                "http://127.0.0.1:1",
                "test",
                "test",
                "openai",
                Value::Array(Vec::new()),
            ),
            AiRuntimeOptions::for_conversation("conversation-1"),
        );
        request.model_attempt = 0;
        assert_eq!(
            request.validate().unwrap_err(),
            "single model step attempt must be greater than zero"
        );
    }
}
