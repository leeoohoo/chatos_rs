// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chatos_ai_runtime::{AiRuntimeResult, AiSingleStepOutcome};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::ai::{AiClient, AiGenerateTextError};

use super::chunking::{contains_source_ref, split_chunks_by_token_limit};
use super::input::build_ai_input;
use super::overflow::is_context_overflow_error;
use super::{SummaryBuildResult, MAX_OVERFLOW_RETRIES};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub(crate) struct CloudSummaryPipelineSpec {
    pub pipeline_revision: String,
    pub prompt_title: String,
    pub managed_prompt: Option<String>,
    pub leaf_directive: String,
    pub merge_directive: String,
    pub token_limit: i64,
    pub split_oversized_items: bool,
    pub log_label: String,
    pub items: Vec<String>,
    #[serde(default)]
    pub resume: Value,
}

impl CloudSummaryPipelineSpec {
    pub(crate) fn validate(&self) -> Result<(), String> {
        if self.items.is_empty() {
            return Err("empty summarize items".to_string());
        }
        if self.token_limit <= 0 {
            return Err("model source capacity must be positive".into());
        }
        for (name, value) in [
            ("pipeline_revision", self.pipeline_revision.as_str()),
            ("prompt_title", self.prompt_title.as_str()),
            ("leaf_directive", self.leaf_directive.as_str()),
            ("merge_directive", self.merge_directive.as_str()),
            ("log_label", self.log_label.as_str()),
        ] {
            if value.trim().is_empty() {
                return Err(format!("{name} must not be empty"));
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum PipelinePhase {
    Leaf,
    Merge,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub(crate) struct CloudSummaryPipelineState {
    pub spec: CloudSummaryPipelineSpec,
    payload_contract: crate::models::structured_payload::MemoryPayloadContract,
    effective_token_limit: i64,
    pub budget: crate::services::model_budget::MemoryModelBudget,
    overflow_retry_count: usize,
    #[serde(default)]
    transient_split_count: usize,
    chunk_count: usize,
    phase: PipelinePhase,
    groups: Vec<Vec<String>>,
    cursor: usize,
    next: Vec<String>,
    merge_round: usize,
}

impl CloudSummaryPipelineState {
    pub(crate) fn new(
        spec: CloudSummaryPipelineSpec,
        payload_contract: crate::models::structured_payload::MemoryPayloadContract,
        budget: crate::services::model_budget::MemoryModelBudget,
    ) -> Result<Self, String> {
        spec.validate()?;
        payload_contract.validate()?;
        let effective_token_limit = spec.token_limit.min(budget.input_limit()?);
        let mut state = Self {
            spec,
            payload_contract,
            effective_token_limit,
            budget,
            overflow_retry_count: 0,
            transient_split_count: 0,
            chunk_count: 0,
            phase: PipelinePhase::Leaf,
            groups: Vec::new(),
            cursor: 0,
            next: Vec::new(),
            merge_round: 0,
        };
        state.reset_leaf_groups()?;
        Ok(state)
    }

    pub(crate) fn result(
        &self,
        structured_payload: serde_json::Value,
    ) -> Result<SummaryBuildResult, String> {
        let text =
            if crate::models::structured_payload::durable_fact_count(&structured_payload)? == 0 {
                String::new()
            } else {
                crate::models::structured_payload::render_payload(&structured_payload)?
            };
        Ok(SummaryBuildResult {
            text,
            structured_payload,
            chunk_count: self.chunk_count,
            overflow_retry_count: self.overflow_retry_count,
        })
    }

    pub(crate) async fn execute_one(
        mut self,
        ai: &AiClient,
        model_attempt: usize,
    ) -> Result<(AiSingleStepOutcome, Self, Option<SummaryBuildResult>), String> {
        if ai.budget() != &self.budget {
            return Err(
                "Memory model identity or capability changed during the frozen generation".into(),
            );
        }
        self.normalize_progress()?;
        let capacity_group = self
            .groups
            .get(self.cursor)
            .cloned()
            .ok_or_else(|| "summary pipeline cursor escaped its active groups".to_string())?;
        let capacity_contract = self.payload_contract_for_group(capacity_group.as_slice())?;
        let directive = format!(
            "{}\n\n{}",
            match self.phase {
                PipelinePhase::Leaf => &self.spec.leaf_directive,
                PipelinePhase::Merge => &self.spec.merge_directive,
            },
            capacity_contract.model_instruction()?
        );
        let empty_input = build_ai_input(self.spec.managed_prompt.as_deref(), &directive, &[]);
        let capacity = ai.payload_source_capacity(
            crate::ai::SUMMARY_SYSTEM_PROMPT,
            &empty_input,
            &capacity_contract.response_format()?,
        )?;
        if capacity < self.effective_token_limit {
            self.effective_token_limit = capacity;
            self.repack_remaining_groups()?;
        }
        self.normalize_progress()?;
        let Some(group) = self.groups.get(self.cursor).cloned() else {
            return Err("summary pipeline cursor escaped its active groups".to_string());
        };

        if self.phase == PipelinePhase::Merge && group.len() <= 1 {
            self.next.extend(group);
            self.cursor = self.cursor.saturating_add(1);
            return self.continue_or_finish("merge_singleton");
        }

        let directive = match self.phase {
            PipelinePhase::Leaf => self.spec.leaf_directive.as_str(),
            PipelinePhase::Merge => self.spec.merge_directive.as_str(),
        };
        let payload_contract = self.payload_contract_for_group(group.as_slice())?;
        let directive = format!("{}\n\n{}", directive, payload_contract.model_instruction()?);
        let input = build_ai_input(
            self.spec.managed_prompt.as_deref(),
            directive.as_str(),
            group.as_slice(),
        );
        let response_format = payload_contract.response_format()?;
        match ai
            .generate_memory_payload_once(
                crate::ai::SUMMARY_SYSTEM_PROMPT,
                input.as_str(),
                None,
                Some(input.chars().count()),
                &response_format,
            )
            .await
        {
            Ok(output) => {
                let payload = match payload_contract.finalize_model_output(output.as_str()) {
                    Ok(payload) => payload,
                    Err(error) if model_attempt <= ai.max_transient_retries() => {
                        return Ok((
                            AiSingleStepOutcome::Retry {
                                retry_input_items: None,
                                error,
                                retry_kind: "memory_payload_validation".to_string(),
                                next_model_attempt: model_attempt.saturating_add(1),
                                backoff_ms: 0,
                            },
                            self,
                            None,
                        ));
                    }
                    Err(error) => {
                        return Ok((
                            AiSingleStepOutcome::Failed {
                                error: format!(
                                    "model memory payload validation exhausted {} retries: {error}",
                                    ai.max_transient_retries()
                                ),
                            },
                            self,
                            None,
                        ));
                    }
                };
                self.next
                    .push(serde_json::to_string(&payload).map_err(|error| error.to_string())?);
                self.cursor = self.cursor.saturating_add(1);
                self.continue_or_finish("summary_pipeline_progress")
            }
            Err(AiGenerateTextError::Retryable {
                message,
                retry_kind,
                backoff_ms,
            }) if model_attempt <= ai.transient_retry_limit(message.as_str()) => Ok((
                AiSingleStepOutcome::Retry {
                    retry_input_items: None,
                    error: message,
                    retry_kind,
                    next_model_attempt: model_attempt.saturating_add(1),
                    backoff_ms,
                },
                self,
                None,
            )),
            Err(AiGenerateTextError::Retryable { message, .. }) => Ok((
                if self.split_after_exhausted_transient(group.as_slice())? {
                    continuation_outcome("summary_transient_split")
                } else {
                    AiSingleStepOutcome::Failed {
                        error: format!(
                            "model request exhausted {} transient retries: {message}",
                            ai.transient_retry_limit(message.as_str())
                        ),
                    }
                },
                self,
                None,
            )),
            Err(AiGenerateTextError::Fatal(error)) if is_context_overflow_error(&error) => {
                self.overflow_retry_count = self.overflow_retry_count.saturating_add(1);
                if self.overflow_retry_count > MAX_OVERFLOW_RETRIES {
                    return Ok((
                        AiSingleStepOutcome::Failed {
                            error: format!(
                                "context overflow after {} retries while building summary: {}",
                                self.overflow_retry_count, self.spec.prompt_title
                            ),
                        },
                        self,
                        None,
                    ));
                }
                let next_limit = self.effective_token_limit / 2;
                if next_limit <= 0 || next_limit >= self.effective_token_limit {
                    return Ok((AiSingleStepOutcome::Failed { error }, self, None));
                }
                self.effective_token_limit = next_limit;
                self.reset_leaf_groups()?;
                Ok((continuation_outcome("summary_context_overflow"), self, None))
            }
            Err(AiGenerateTextError::Fatal(error)) => {
                Ok((AiSingleStepOutcome::Failed { error }, self, None))
            }
        }
    }

    fn continue_or_finish(
        mut self,
        reason: &str,
    ) -> Result<(AiSingleStepOutcome, Self, Option<SummaryBuildResult>), String> {
        self.normalize_progress()?;
        if self.groups.is_empty() {
            return Err("summary pipeline produced no groups".to_string());
        }
        if self.cursor < self.groups.len() {
            return Ok((continuation_outcome(reason), self, None));
        }

        if self.next.len() == 1 {
            let output = self
                .next
                .first()
                .cloned()
                .ok_or_else(|| "summary pipeline lost final output".to_string())?;
            let payload = self
                .payload_contract
                .finalize_model_output(output.as_str())?;
            let result = self.result(payload.clone())?;
            let content = serde_json::to_string(&payload).map_err(|error| error.to_string())?;
            return Ok((final_outcome(content), self, Some(result)));
        }
        if self.next.is_empty() {
            return Err("summary pipeline produced no output".to_string());
        }
        // Every merge must reduce the number of outstanding items. Termination
        // follows from the frozen input, without an arbitrary round ceiling.
        if self.phase == PipelinePhase::Merge
            && self.next.len() >= self.groups.iter().map(Vec::len).sum::<usize>()
        {
            return Ok((
                AiSingleStepOutcome::Failed {
                    error: "summary merge made no progress".into(),
                },
                self,
                None,
            ));
        }

        self.phase = PipelinePhase::Merge;
        self.merge_round = self.merge_round.saturating_add(1);
        self.groups =
            split_chunks_by_token_limit(self.next.as_slice(), self.effective_token_limit, false);
        self.cursor = 0;
        self.next.clear();
        if self.groups.iter().all(|group| group.len() <= 1) {
            return Ok((
                AiSingleStepOutcome::Failed {
                    error: "context_length_exceeded: merge chunks are individually oversized"
                        .to_string(),
                },
                self,
                None,
            ));
        }
        Ok((continuation_outcome("summary_merge_round"), self, None))
    }

    fn repack_remaining_groups(&mut self) -> Result<(), String> {
        let pending = self.groups[self.cursor..]
            .iter()
            .flatten()
            .cloned()
            .collect::<Vec<_>>();
        let mut groups = self.groups[..self.cursor].to_vec();
        groups.extend(split_chunks_by_token_limit(
            &pending,
            self.effective_token_limit,
            self.phase == PipelinePhase::Leaf && self.spec.split_oversized_items,
        ));
        self.groups = groups;
        self.validate_group_capacity()?;
        self.chunk_count = self.chunk_count.max(self.groups.len());
        Ok(())
    }

    fn normalize_progress(&mut self) -> Result<(), String> {
        if self.groups.is_empty() {
            return Err("summary pipeline has no active groups".to_string());
        }
        Ok(())
    }

    fn validate_group_capacity(&self) -> Result<(), String> {
        if self.groups[self.cursor..].iter().any(|group| {
            group
                .iter()
                .map(|item| super::estimate_tokens_text(item))
                .sum::<i64>()
                > self.effective_token_limit
        }) {
            return Err(
                "model input has insufficient room for a source chunk and its envelope".into(),
            );
        }
        Ok(())
    }

    fn split_after_exhausted_transient(&mut self, group: &[String]) -> Result<bool, String> {
        let next_limit = self.effective_token_limit / 2;
        let group_tokens = group
            .iter()
            .map(|item| super::estimate_tokens_text(item))
            .sum::<i64>();
        if next_limit <= 0 || next_limit >= self.effective_token_limit || group_tokens <= next_limit
        {
            return Ok(false);
        }
        self.transient_split_count = self.transient_split_count.saturating_add(1);
        self.effective_token_limit = next_limit;
        self.reset_leaf_groups()?;
        Ok(true)
    }

    fn payload_contract_for_group(
        &self,
        group: &[String],
    ) -> Result<crate::models::structured_payload::MemoryPayloadContract, String> {
        let source_refs = self
            .payload_contract
            .source_refs
            .iter()
            .filter(|source_ref| {
                group
                    .iter()
                    .any(|item| contains_source_ref(item, source_ref.as_str()))
            })
            .cloned()
            .collect::<Vec<_>>();
        if source_refs.is_empty() {
            return Err(
                "summary pipeline group contains no frozen source reference identifier".to_string(),
            );
        }
        let mut contract = self.payload_contract.clone();
        contract.source_refs = source_refs;
        contract
            .supersession_candidates
            .retain(|candidate| group.iter().any(|item| item.contains(candidate.as_str())));
        contract.validate()?;
        Ok(contract)
    }

    fn reset_leaf_groups(&mut self) -> Result<(), String> {
        self.phase = PipelinePhase::Leaf;
        self.groups = split_chunks_by_token_limit(
            self.spec.items.as_slice(),
            self.effective_token_limit,
            self.spec.split_oversized_items,
        );
        if self.groups.is_empty() {
            return Err("no chunks".to_string());
        }
        self.chunk_count = self.groups.len();
        self.cursor = 0;
        self.next.clear();
        self.merge_round = 0;
        self.validate_group_capacity()?;
        Ok(())
    }
}

fn continuation_outcome(reason: &str) -> AiSingleStepOutcome {
    AiSingleStepOutcome::Continue {
        response: AiRuntimeResult {
            content: String::new(),
            reasoning: None,
            tool_calls: None,
            finish_reason: Some(reason.to_string()),
            usage: None,
            response_id: None,
            response_output_items: Vec::new(),
            request_input_items: Vec::new(),
        },
        input_items: Vec::new(),
        reason: reason.to_string(),
    }
}

fn final_outcome(content: String) -> AiSingleStepOutcome {
    AiSingleStepOutcome::Final(AiRuntimeResult {
        content,
        reasoning: None,
        tool_calls: None,
        finish_reason: Some("stop".to_string()),
        usage: Some(json!({"pipeline": "memory_engine_summary"})),
        response_id: None,
        response_output_items: Vec::new(),
        request_input_items: Vec::new(),
    })
}

#[cfg(test)]
mod tests;
