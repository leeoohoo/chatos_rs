// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use async_trait::async_trait;
use chatos_ai_runtime::{
    message_item,
    tool_call::{clone_tool_call_arguments, extract_tool_call_id, extract_tool_call_name},
    AiRuntimeResult, AiSingleStepOutcome, ContextualTurnError, ContextualTurnRequest,
    ContextualTurnRunner, DEFAULT_MODEL_REQUEST_MAX_RETRIES, MEMORY_RECALL_CHANGED_CODE,
};
use chatos_local_agent_protocol::{
    incomplete_task_acceptance_checks, task_acceptance_report_for_run,
    task_acceptance_report_is_terminal, validate_task_acceptance_report, LocalAgentRunClaim,
    LocalAgentStepOutcome, LocalAgentToolCall,
};
use chatos_local_agent_runtime::{
    LocalAgentProfile, LocalAgentRuntime, ModelTransportClaim, SavedModelStep,
};
use chatos_mcp_runtime::ToolResult;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    sync::Arc,
    time::{SystemTime, UNIX_EPOCH},
};
use tracing::Instrument;
use uuid::Uuid;

const MEMORY_CONTEXT_RETRY_WINDOW_MS: i64 = 90_000;
const MEMORY_CONTEXT_RETRY_DELAY_MS: i64 = 5_000;

#[async_trait]
pub trait LocalAiStepExecutor: Send + Sync {
    fn model_step_runtime(&self) -> Option<&LocalAgentRuntime> {
        None
    }

    async fn execute_ai_step(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<ExecutedLocalAiStep, ContextualTurnError>;
}

#[derive(Serialize, Deserialize)]
pub struct ExecutedLocalAiStep {
    pub outcome: AiSingleStepOutcome,
    pub tool_definitions: Vec<Value>,
}

#[async_trait]
pub trait LocalToolHookGate: Send + Sync {
    async fn gate_tool_outcome(
        &self,
        claim: &LocalAgentRunClaim,
        outcome: LocalAgentStepOutcome,
        tool_definitions: &[Value],
    ) -> Result<LocalAgentStepOutcome, String>;

    async fn recover_tool_outcome(
        &self,
        _claim: &LocalAgentRunClaim,
        _outcome: LocalAgentStepOutcome,
        _tool_definitions: &[Value],
    ) -> Result<LocalAgentStepOutcome, String> {
        Err("Hook execution could not be confirmed".into())
    }
}

#[async_trait]
impl<T> LocalToolHookGate for Arc<T>
where
    T: LocalToolHookGate + ?Sized,
{
    async fn gate_tool_outcome(
        &self,
        claim: &LocalAgentRunClaim,
        outcome: LocalAgentStepOutcome,
        tool_definitions: &[Value],
    ) -> Result<LocalAgentStepOutcome, String> {
        (**self)
            .gate_tool_outcome(claim, outcome, tool_definitions)
            .await
    }

    async fn recover_tool_outcome(
        &self,
        claim: &LocalAgentRunClaim,
        outcome: LocalAgentStepOutcome,
        tool_definitions: &[Value],
    ) -> Result<LocalAgentStepOutcome, String> {
        (**self)
            .recover_tool_outcome(claim, outcome, tool_definitions)
            .await
    }
}

pub struct PreparedLocalAiStep {
    pub runner: Arc<ContextualTurnRunner>,
    pub request: ContextualTurnRequest,
    pub reason: String,
    pub external_tool_results: Vec<ToolResult>,
}

#[async_trait]
pub trait LocalAiStepPlanner: Send + Sync {
    /// Resolves the current model revision, prompt/context, tools and transient
    /// credentials for exactly one request. Long-lived secrets must not be
    /// copied into the Run checkpoint returned by this planner.
    async fn prepare_ai_step(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<PreparedLocalAiStep, String>;
}

pub struct ChatosAiRuntimeStepExecutor {
    planner: Arc<dyn LocalAiStepPlanner>,
    durable_step_runtime: Option<Arc<LocalAgentRuntime>>,
}

impl ChatosAiRuntimeStepExecutor {
    pub fn new<P>(planner: P) -> Self
    where
        P: LocalAiStepPlanner + 'static,
    {
        Self {
            planner: Arc::new(planner),
            durable_step_runtime: None,
        }
    }

    pub fn with_durable_step_runtime(mut self, runtime: Arc<LocalAgentRuntime>) -> Self {
        self.durable_step_runtime = Some(runtime);
        self
    }
}

#[async_trait]
impl LocalAiStepExecutor for ChatosAiRuntimeStepExecutor {
    fn model_step_runtime(&self) -> Option<&LocalAgentRuntime> {
        self.durable_step_runtime.as_deref()
    }

    async fn execute_ai_step(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<ExecutedLocalAiStep, ContextualTurnError> {
        if let Some(runtime) = self.model_step_runtime() {
            if let Some(
                SavedModelStep::Response(response) | SavedModelStep::ToolHooksPending(response),
            ) = runtime
                .load_model_step_for_host_worker(claim)
                .await
                .map_err(|error| error.to_string())?
            {
                return serde_json::from_value(response).map_err(|error| error.to_string().into());
            }
        }
        let mut prepared = self.planner.prepare_ai_step(claim).await?;
        if prepared.reason.trim().is_empty() {
            return Err("Local AI step reason must not be empty".to_string().into());
        }
        prepared
            .runner
            .persist_external_tool_results(
                &prepared.request.runtime_options,
                prepared.external_tool_results.as_slice(),
            )
            .await?;
        let iteration = usize::try_from(claim.run.iteration)
            .map_err(|_| "Local Agent iteration exceeds usize".to_string())?;
        let model_attempt = usize::try_from(claim.run.model_attempt)
            .map_err(|_| "model attempt exceeds usize".to_string())?;
        let attempt_limit = prepared
            .request
            .model_request
            .max_transient_retries
            .unwrap_or(DEFAULT_MODEL_REQUEST_MAX_RETRIES)
            .saturating_add(1);
        let attempt_limit = u32::try_from(attempt_limit).unwrap_or(u32::MAX);
        let tool_definitions = prepared.request.model_request.tools.clone();
        let prior_observer = prepared
            .request
            .runtime_options
            .callbacks
            .on_model_transport_phase
            .take();
        let telemetry = self.durable_step_runtime.clone();
        let telemetry_claim = ModelTransportClaim::from(claim);
        prepared
            .request
            .runtime_options
            .callbacks
            .on_model_transport_phase = Some(Arc::new(move |phase| {
            if let Some(observer) = &prior_observer {
                observer(phase.clone());
            }
            if let Some(runtime) = &telemetry {
                if let Ok(observed_at) = system_now_unix_ms() {
                    runtime.queue_model_transport_for_host_worker(
                        telemetry_claim.clone(),
                        phase,
                        observed_at,
                    );
                }
            }
        }));
        let outcome = prepared
            .runner
            .execute_once_before_dispatch(
                prepared.request,
                iteration,
                prepared.reason,
                model_attempt,
                || async {
                    if let Some(runtime) = self.model_step_runtime() {
                        let admitted = runtime
                            .register_model_dispatch_for_host_worker(claim, attempt_limit)
                            .await
                            .map_err(|error| error.to_string())?;
                        if !admitted {
                            return Err(ContextualTurnError::ModelAttemptsExhausted);
                        }
                    }
                    Ok(())
                },
            )
            .instrument(tracing::info_span!(
                "local_model_step",
                run_id = %claim.run.run_id,
                iteration,
                model_attempt
            ))
            .await?;
        let executed = ExecutedLocalAiStep {
            outcome,
            tool_definitions,
        };
        if let Some(runtime) = self.model_step_runtime() {
            if matches!(
                executed.outcome,
                AiSingleStepOutcome::Final(_)
                    | AiSingleStepOutcome::ToolCommand { .. }
                    | AiSingleStepOutcome::Continue { .. }
            ) {
                let response =
                    serde_json::to_value(&executed).map_err(|error| error.to_string())?;
                runtime
                    .save_model_step_for_host_worker(claim, &SavedModelStep::Response(response))
                    .await
                    .map_err(|error| error.to_string())?;
            }
        }
        Ok(executed)
    }
}

pub trait ToolSafetyPolicy: Send + Sync {
    fn is_side_effecting(&self, tool_name: &str) -> bool;

    fn requires_approval(&self, tool_name: &str) -> bool {
        self.is_side_effecting(tool_name)
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct ConservativeToolSafetyPolicy;

impl ToolSafetyPolicy for ConservativeToolSafetyPolicy {
    fn is_side_effecting(&self, _tool_name: &str) -> bool {
        true
    }
}

#[derive(Debug, Clone, Default)]
pub struct NamedReadOnlyTools {
    read_only: HashSet<String>,
    approval_exempt: HashSet<String>,
}

impl NamedReadOnlyTools {
    pub fn new<I, S>(tool_names: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        Self {
            read_only: tool_names
                .into_iter()
                .map(Into::into)
                .map(|value: String| value.trim().to_string())
                .filter(|value| !value.is_empty())
                .collect(),
            approval_exempt: HashSet::new(),
        }
    }

    pub fn with_approval_exempt<I, S>(mut self, tool_names: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.approval_exempt.extend(
            tool_names
                .into_iter()
                .map(Into::into)
                .map(|value: String| value.trim().to_string())
                .filter(|value| !value.is_empty()),
        );
        self
    }
}

impl ToolSafetyPolicy for NamedReadOnlyTools {
    fn is_side_effecting(&self, tool_name: &str) -> bool {
        !self.read_only.contains(tool_name)
    }

    fn requires_approval(&self, tool_name: &str) -> bool {
        self.is_side_effecting(tool_name)
            && !self.approval_exempt.contains(tool_name)
            // External MCP authorization is enforced by the request-scoped
            // native adapter and the MCP provider itself. The former Task
            // Runner did not add a second generic Host approval to every MCP
            // call; doing so here would also leave these calls permanently
            // pending because project approval handlers cannot interpret them.
            && !tool_name.starts_with("external_mcp__")
    }
}

type ProfileClock = Arc<dyn Fn() -> Result<i64, String> + Send + Sync>;

pub struct DurableAiProfile {
    executor: Arc<dyn LocalAiStepExecutor>,
    tool_safety: Arc<dyn ToolSafetyPolicy>,
    clock: ProfileClock,
    tool_hook_gate: Option<Arc<dyn LocalToolHookGate>>,
}

impl DurableAiProfile {
    pub fn new<E, P>(executor: E, tool_safety: P) -> Self
    where
        E: LocalAiStepExecutor + 'static,
        P: ToolSafetyPolicy + 'static,
    {
        Self::with_clock(executor, tool_safety, Arc::new(system_now_unix_ms))
    }

    pub fn with_clock<E, P>(executor: E, tool_safety: P, clock: ProfileClock) -> Self
    where
        E: LocalAiStepExecutor + 'static,
        P: ToolSafetyPolicy + 'static,
    {
        Self {
            executor: Arc::new(executor),
            tool_safety: Arc::new(tool_safety),
            clock,
            tool_hook_gate: None,
        }
    }

    pub fn with_tool_hook_gate<G>(mut self, gate: G) -> Self
    where
        G: LocalToolHookGate + 'static,
    {
        self.tool_hook_gate = Some(Arc::new(gate));
        self
    }
}

#[async_trait]
impl LocalAgentProfile for DurableAiProfile {
    async fn execute_step(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<LocalAgentStepOutcome, String> {
        if let Some(deadline) = claim.memory_context_deadline_unix_ms {
            if (self.clock)()? >= deadline {
                return Ok(memory_context_retry_exhausted());
            }
        }
        let recovering_hooks = if let Some(runtime) = self.executor.model_step_runtime() {
            matches!(
                runtime
                    .load_model_step_for_host_worker(claim)
                    .await
                    .map_err(|error| error.to_string())?,
                Some(SavedModelStep::ToolHooksPending(_))
            )
        } else {
            false
        };
        if recovering_hooks && self.tool_hook_gate.is_none() {
            return Ok(LocalAgentStepOutcome::NeedsReview {
                reason: "已保存模型结果，Hook 执行结果需要确认。".into(),
                detail: json!({"phase":"trusted_plugin_hook", "reason_code":"hook_result_unconfirmed"}),
            });
        }
        let executed = match self.executor.execute_ai_step(claim).await {
            Ok(executed) => executed,
            Err(ContextualTurnError::MemoryRecallChanged) => {
                return Ok(retry_memory_context(claim, (self.clock)()?));
            }
            Err(ContextualTurnError::ModelAttemptsExhausted) => {
                return Ok(LocalAgentStepOutcome::Fail {
                    error: "模型请求已用完本轮的自动重试次数。".into(),
                    detail: json!({"phase": "model_request", "reason_code": "model_attempts_exhausted"}),
                });
            }
            Err(ContextualTurnError::Other(error)) => return Err(error),
        };
        let has_response = matches!(
            executed.outcome,
            AiSingleStepOutcome::Final(_)
                | AiSingleStepOutcome::ToolCommand { .. }
                | AiSingleStepOutcome::Continue { .. }
        );
        let storage = self.executor.model_step_runtime().filter(|_| has_response);
        let hook_response = if storage.is_some()
            && self.tool_hook_gate.is_some()
            && matches!(executed.outcome, AiSingleStepOutcome::ToolCommand { .. })
        {
            Some(serde_json::to_value(&executed).map_err(|error| error.to_string())?)
        } else {
            None
        };
        let outcome = reduce_ai_step_outcome_for_claim(
            executed.outcome,
            claim,
            (self.clock)()?,
            self.tool_safety.as_ref(),
        )?;
        let outcome = match self.tool_hook_gate.as_ref() {
            Some(gate) => {
                if let (Some(storage), Some(response), LocalAgentStepOutcome::WaitForTool { .. }) =
                    (storage, hook_response, &outcome)
                {
                    storage
                        .save_model_step_for_host_worker(
                            claim,
                            &SavedModelStep::ToolHooksPending(response),
                        )
                        .await
                        .map_err(|error| error.to_string())?;
                }
                let result = if recovering_hooks {
                    gate.recover_tool_outcome(claim, outcome, &executed.tool_definitions)
                        .await
                } else {
                    gate.gate_tool_outcome(claim, outcome, &executed.tool_definitions)
                        .await
                };
                result.unwrap_or_else(|error| LocalAgentStepOutcome::NeedsReview {
                    reason: "trusted tool Hook gate failed closed".to_string(),
                    detail: json!({
                        "phase": "trusted_plugin_hook",
                        "error": error,
                    }),
                })
            }
            None => outcome,
        };
        if let Some(storage) = storage {
            storage
                .save_model_step_for_host_worker(claim, &SavedModelStep::Outcome(outcome.clone()))
                .await
                .map_err(|error| error.to_string())?;
        }
        Ok(outcome)
    }
}

fn retry_memory_context(claim: &LocalAgentRunClaim, now: i64) -> LocalAgentStepOutcome {
    let deadline = claim
        .memory_context_deadline_unix_ms
        .unwrap_or_else(|| now.saturating_add(MEMORY_CONTEXT_RETRY_WINDOW_MS));
    let resume_at = now.saturating_add(MEMORY_CONTEXT_RETRY_DELAY_MS);
    if resume_at >= deadline {
        memory_context_retry_exhausted()
    } else {
        LocalAgentStepOutcome::RetryMemoryContext {
            resume_at_unix_ms: resume_at,
            deadline_unix_ms: deadline,
        }
    }
}

fn memory_context_retry_exhausted() -> LocalAgentStepOutcome {
    LocalAgentStepOutcome::Fail {
        error: "Memory 持续更新，未能在等待时间内读到一致的上下文。".to_string(),
        detail: json!({
            "phase": "memory_context",
            "reason_code": MEMORY_RECALL_CHANGED_CODE,
            "retry_window_ms": MEMORY_CONTEXT_RETRY_WINDOW_MS,
        }),
    }
}

fn reduce_ai_step_outcome_for_claim(
    outcome: AiSingleStepOutcome,
    claim: &LocalAgentRunClaim,
    now_unix_ms: i64,
    tool_safety: &dyn ToolSafetyPolicy,
) -> Result<LocalAgentStepOutcome, String> {
    let outcome = if pending_task_replacement(claim) {
        match outcome {
            AiSingleStepOutcome::Final(response) => {
                return Ok(LocalAgentStepOutcome::Continue {
                    checkpoint: response_checkpoint(
                        response,
                        Some(json!({
                            "reason": "task_replacement_required",
                            "input_items": [task_replacement_required_message()]
                        })),
                    ),
                });
            }
            outcome => outcome,
        }
    } else {
        outcome
    };
    if claim.run.profile_key == "task_execution"
        && claim.run.owner_entity_type == "task"
        && claim
            .run
            .input
            .get("acceptance_report_version")
            .and_then(Value::as_u64)
            == Some(1)
    {
        if let Some(report) = task_acceptance_report_for_run(&claim.run) {
            validate_task_acceptance_report(&claim.run.input, report)?;
            if task_acceptance_report_is_terminal(&claim.run.input, report)? {
                // The Host-validated report already contains the exact final response.
                // A later relay-model timeout or oversized response cannot undo it.
                let mut output = match &outcome {
                    AiSingleStepOutcome::Final(response) => response_value(response.clone()),
                    _ => json!({"delivery_recovered_from_terminal_report": true}),
                };
                output["content"] = report["final_response"].clone();
                output["task_acceptance"] = report.clone();
                return Ok(LocalAgentStepOutcome::Succeed { output });
            }
            if let AiSingleStepOutcome::Final(response) = &outcome {
                return Ok(LocalAgentStepOutcome::Continue {
                    checkpoint: response_checkpoint(
                        response.clone(),
                        Some(json!({
                            "reason": "task_acceptance_incomplete",
                            "input_items": [task_acceptance_incomplete_message(
                                &claim.run.input,
                                report,
                            )?]
                        })),
                    ),
                });
            }
        }
    }
    if selected_plugin_task_handoff_required(claim) {
        if let AiSingleStepOutcome::Final(response) = outcome {
            return Ok(LocalAgentStepOutcome::Continue {
                checkpoint: response_checkpoint(
                    response,
                    Some(json!({
                        "reason": "selected_plugin_task_handoff_required",
                        "input_items": [selected_plugin_task_handoff_required_message()]
                    })),
                ),
            });
        }
    }
    if claim.run.profile_key == "task_execution"
        && claim.run.owner_entity_type == "task"
        && !task_outcome_reported(claim.run.continuation_input.as_ref())
        && task_acceptance_report_for_run(&claim.run).is_none()
    {
        return match outcome {
            AiSingleStepOutcome::Final(response) => Ok(LocalAgentStepOutcome::Continue {
                checkpoint: response_checkpoint(
                    response,
                    Some(json!({
                        "reason": "task_outcome_required",
                        "input_items": [task_outcome_report_required_message()]
                    })),
                ),
            }),
            outcome => reduce_ai_step_outcome(outcome, now_unix_ms, tool_safety),
        };
    }
    reduce_ai_step_outcome(outcome, now_unix_ms, tool_safety)
}

fn pending_task_replacement(claim: &LocalAgentRunClaim) -> bool {
    claim.run.profile_key == "main_chat"
        && claim
            .run
            .input
            .pointer("/task_followup_review/replacement_pending")
            .and_then(Value::as_bool)
            == Some(true)
}

fn task_replacement_required_message() -> Value {
    message_item(
        "system",
        Value::String(
            "[Task Replacement Required]\nThe follow-up review marked one or more outdated Tasks for replacement. Do not finish this turn or revive the old contract. Create the corrected Task or Task graph now and name the held Tasks it replaces in supersedes_task_ids. Graph creation atomically cancels the held old Tasks, inserts the replacements, and records the replacement chain."
                .to_string(),
        ),
    )
}

fn selected_plugin_task_handoff_required(claim: &LocalAgentRunClaim) -> bool {
    claim.run.profile_key == "main_chat"
        && claim
            .run
            .input
            .pointer("/explicit_capability_selection/kind")
            .and_then(Value::as_str)
            == Some("plugin")
        && !claim
            .run
            .continuation_input
            .as_ref()
            .and_then(|value| value.get("invocations"))
            .and_then(Value::as_array)
            .is_some_and(|invocations| {
                invocations.iter().any(|invocation| {
                    invocation.get("tool_name").and_then(Value::as_str)
                        == Some("wait_for_task_completion")
                        && invocation.get("status").and_then(Value::as_str) == Some("succeeded")
                        && invocation
                            .get("result")
                            .and_then(|result| result.get("accepted"))
                            .and_then(Value::as_bool)
                            == Some(true)
                })
            })
}

fn selected_plugin_task_handoff_required_message() -> Value {
    message_item(
        "system",
        Value::String(
            "[Selected Plugin Task Handoff Required]\nThe previous response cannot finish this Main Chat turn because the user explicitly selected a Plugin and no durable Task handoff has been accepted. Call `create_task` now for the user's requested deliverable; the Host will bind the exact selected Plugin. Do not answer the request in Main Chat and do not ask clarification questions here. Enable Ask User on the Task when task-local blocking details may be needed, so the Task can ask there. After arranging the Task, call `wait_for_task_completion` exactly once."
                .to_string(),
        ),
    )
}

fn task_outcome_reported(continuation: Option<&Value>) -> bool {
    continuation
        .and_then(|value| value.get("invocations"))
        .and_then(Value::as_array)
        .is_some_and(|invocations| {
            invocations.iter().any(|invocation| {
                invocation.get("tool_name").and_then(Value::as_str)
                    == Some("task_run_process_report_outcome")
                    && invocation.get("status").and_then(Value::as_str) == Some("succeeded")
                    && invocation
                        .get("result")
                        .and_then(|result| result.get("reported"))
                        .and_then(Value::as_bool)
                        == Some(true)
            })
        })
}

fn task_outcome_report_required_message() -> Value {
    message_item(
        "system",
        Value::String(
            "[Task Outcome Required]\nThe previous response cannot finish this run because no explicit terminal Task outcome was reported. Complete all safe work in scope and call `task_run_process_report_outcome` with the actual result_status, exact final_response, and one verdict per frozen check. If the Host supplied an empty checklist, use acceptance_checks=[] and describe actual verification or the unresolved delivery gap in reason. Use a structured blocker when blocked. For a nonempty checklist, continue checking every actionable criterion and mark proven items through `task_run_process_record_process.acceptance_checks`. Successful completion requires at least one passed check. An inferred criterion shown to refer to a nonexistent feature or an unrelated scope can be not_applicable with concrete evidence, subject to the Host's contract. Do not use it for missing access, missing data, incomplete testing, or a user requirement. If a criterion genuinely requires user or external intervention, mark that criterion blocked, finish every other actionable criterion, and report result_status=blocked only when all checks are passed, externally blocked, or legitimately not_applicable. Failed and not_verified findings do not permit completion. Obey final_response_max_chars including Markdown and whitespace."
                .to_string(),
        ),
    )
}

fn task_acceptance_incomplete_message(input: &Value, report: &Value) -> Result<Value, String> {
    let remaining = incomplete_task_acceptance_checks(input, report)?;
    let (blocked, actionable): (Vec<_>, Vec<_>) = remaining.into_iter().partition(|check| {
        check
            .get("criterion_index")
            .is_some_and(|index| !index.is_null())
            && check.get("status").and_then(Value::as_str) == Some("blocked")
    });
    Ok(message_item(
        "system",
        Value::String(
            json!({
                "type": "task_acceptance_gate",
                "completion_allowed": false,
                "guidance": "Do not finish or repeat the summary. Continue the same Task with the available tools and resolve every actionable remaining criterion. Preserve genuinely blocked criteria and do not retry them unless the external condition changed. A blocked criterion does not waive other checks: report the Task as blocked only after every other criterion has passed. Update the live checklist as evidence changes. Never relabel a criterion as passed without concrete evidence.",
                "actionable_acceptance_checks": actionable,
                "blocked_acceptance_checks": blocked,
            })
            .to_string(),
        ),
    ))
}

pub fn reduce_ai_step_outcome(
    outcome: AiSingleStepOutcome,
    now_unix_ms: i64,
    tool_safety: &dyn ToolSafetyPolicy,
) -> Result<LocalAgentStepOutcome, String> {
    match outcome {
        AiSingleStepOutcome::Final(response) => Ok(LocalAgentStepOutcome::Succeed {
            output: response_value(response),
        }),
        AiSingleStepOutcome::ToolCommand {
            response,
            tool_calls,
        } => {
            let calls = decode_tool_calls(&tool_calls, tool_safety)?;
            Ok(LocalAgentStepOutcome::WaitForTool {
                batch_id: Uuid::new_v4().to_string(),
                tool_calls: calls,
                checkpoint: response_checkpoint(response, None),
            })
        }
        AiSingleStepOutcome::Continue {
            response,
            input_items,
            reason,
        } => Ok(LocalAgentStepOutcome::Continue {
            checkpoint: response_checkpoint(
                response,
                Some(json!({"reason": reason, "input_items": input_items})),
            ),
        }),
        AiSingleStepOutcome::Retry {
            error,
            retry_kind,
            next_model_attempt,
            backoff_ms,
        } => {
            let backoff = i64::try_from(backoff_ms)
                .map_err(|_| "model retry backoff exceeds i64".to_string())?;
            let resume_at_unix_ms = now_unix_ms
                .checked_add(backoff)
                .ok_or_else(|| "model retry timestamp overflow".to_string())?;
            Ok(LocalAgentStepOutcome::Retry {
                resume_at_unix_ms,
                next_model_attempt: u32::try_from(next_model_attempt)
                    .map_err(|_| "model attempt exceeds u32".to_string())?,
                reason: json!({
                    "error": error,
                    "retry_kind": retry_kind,
                    "next_model_attempt": next_model_attempt
                })
                .to_string(),
            })
        }
        AiSingleStepOutcome::Failed { error } => Ok(LocalAgentStepOutcome::Fail {
            error,
            detail: json!({"phase": "model_step"}),
        }),
        AiSingleStepOutcome::Cancelled => Ok(LocalAgentStepOutcome::Pause {
            reason: "model step was cancelled before the Run cancellation committed".to_string(),
        }),
    }
}

fn decode_tool_calls(
    tool_calls: &Value,
    tool_safety: &dyn ToolSafetyPolicy,
) -> Result<Vec<LocalAgentToolCall>, String> {
    let calls = tool_calls
        .as_array()
        .ok_or_else(|| "AI runtime tool_calls must be an array".to_string())?;
    if calls.is_empty() {
        return Err("AI runtime returned an empty tool call batch".to_string());
    }
    calls
        .iter()
        .map(|call| {
            let call_id = extract_tool_call_id(call)
                .ok_or_else(|| "AI runtime tool call is missing call_id".to_string())?;
            let tool_name = extract_tool_call_name(call)
                .ok_or_else(|| "AI runtime tool call is missing name".to_string())?;
            let arguments = decode_arguments(clone_tool_call_arguments(call))?;
            Ok(LocalAgentToolCall {
                call_id: call_id.to_string(),
                tool_name: tool_name.to_string(),
                arguments,
                side_effecting: tool_safety.is_side_effecting(tool_name),
                requires_approval: tool_safety.requires_approval(tool_name),
            })
        })
        .collect()
}

fn decode_arguments(arguments: Value) -> Result<Value, String> {
    match arguments {
        Value::String(value) => {
            if value.trim().is_empty() {
                Ok(json!({}))
            } else {
                serde_json::from_str(&value)
                    .map_err(|error| format!("decode tool call arguments failed: {error}"))
            }
        }
        value => Ok(value),
    }
}

fn response_checkpoint(response: AiRuntimeResult, continuation: Option<Value>) -> Value {
    json!({
        "response": response_value(response),
        "continuation": continuation
    })
}

fn response_value(response: AiRuntimeResult) -> Value {
    json!({
        "content": response.content,
        "reasoning": response.reasoning,
        "tool_calls": response.tool_calls,
        "finish_reason": response.finish_reason,
        "usage": response.usage,
        "response_id": response.response_id,
        "response_output_items": response.response_output_items,
        "request_input_items": response.request_input_items
    })
}

fn system_now_unix_ms() -> Result<i64, String> {
    let duration = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|error| error.to_string())?;
    i64::try_from(duration.as_millis()).map_err(|_| "Unix time overflow".to_string())
}

#[cfg(test)]
mod tests;
