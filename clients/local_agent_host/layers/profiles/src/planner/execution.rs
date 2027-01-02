#[async_trait]
impl LocalAiStepPlanner for ControlPlaneLocalAiStepPlanner {
    async fn prepare_ai_step(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<PreparedLocalAiStep, String> {
        if claim.run.profile_key != self.profile_key {
            return Err(format!(
                "planner for {} cannot execute profile {}",
                self.profile_key, claim.run.profile_key
            ));
        }
        // Both snapshots are scoped to the same immutable claim. Overlap their
        // reads without caching permissions, credentials or a previous turn's model.
        let model = async {
            let mut runtime = self
                .model_resolver
                .resolve_model_runtime(
                    &claim.run.owner_user_id,
                    &claim.run.model_config_ref,
                    &claim.run.model_config_revision,
                )
                .await?;
            if !runtime.model_config.provider_managed_limits {
                runtime.model_config.max_output_tokens = None;
            }
            runtime.model_config.provider_managed_limits = true;
            runtime.model_config.validate_model_capability()?;
            apply_run_thinking_level(&mut runtime.model_config, &claim.run.input)?;
            Ok::<_, String>(runtime)
        };
        let (mut transient, mut capabilities) = tokio::try_join!(
            biased;
            model,
            self.capability_resolver.resolve_capabilities(
                &claim.run.owner_user_id,
                self.profile_key,
                &claim.run.capability_policy_revision,
            ),
        )?;
        capabilities.tools = merge_local_tools(
            capabilities.tools,
            &self.local_tools,
            &self.local_tool_prefixes,
        )?;
        let history_tool = chatos_local_agent_protocol::SEARCH_PROJECT_HISTORY_TOOL_NAME;
        capabilities
            .tools
            .retain(|tool| tool_name(tool) != Some(history_tool));
        if self.memory_source_id.is_some()
            && chatos_local_agent_protocol::bound_history_project(&claim.run.input).is_some()
        {
            capabilities
                .tools
                .push(crate::planner_tools::project_history_tool());
        }
        if self.profile_key == TASK_EXECUTION_PROFILE_KEY {
            capabilities.tools = task_scoped_tools(capabilities.tools, &claim.run.input)?;
        } else if self.profile_key == MAIN_CHAT_PROFILE_KEY {
            capabilities.tools = main_chat_scoped_tools(capabilities.tools, &claim.run.input);
            capabilities.tools = scope_agent_direct_tools(capabilities.tools, &claim.run.input);
        }
        configure_attachment_tools(&mut capabilities.tools);
        if claim.run.input.get("team_executor_context").is_none() {
            capabilities
                .prefixed_input_items
                .extend(self.local_prefixed_input_items.clone());
        }
        // Refresh even for resumed Tasks; page text is not the runtime clock.
        capabilities
            .prefixed_input_items
            .push(runtime_clock_context());
        capabilities
            .prefixed_input_items
            .push(bound_project_context(&claim.run.input));
        capabilities
            .prefixed_input_items
            .push(bound_remote_connection_context(
                &claim.run.input,
                self.profile_key == MAIN_CHAT_PROFILE_KEY,
            ));
        if let Some(provider) = self.hook_context_provider.as_ref() {
            capabilities
                .prefixed_input_items
                .extend(provider.prefixed_context(claim).await?);
        }
        let configured_instructions = merge_instructions(
            capabilities.instructions,
            transient.model_config.instructions,
        );
        let configured_instructions = merge_instructions(
            agent_direct_instructions(&claim.run.input)?,
            configured_instructions,
        );
        transient.model_config.instructions = if self.profile_key == TASK_EXECUTION_PROFILE_KEY {
            merge_instructions(
                Some(TASK_EXECUTION_WORKSPACE_INSTRUCTIONS.to_string()),
                configured_instructions,
            )
        } else {
            configured_instructions
        };
        // Discard the route-only exchange of a Run checkpointed by an older Host.
        let (mut current_input_items, reason) = if self.profile_key == MAIN_CHAT_PROFILE_KEY
            && checkpoint_is_task_route_phase(&claim.run.checkpoint)
        {
            initial_step_input(
                &claim.run.input,
                self.initial_text_field,
                claim.run.model_attempt,
            )?
        } else {
            durable_step_input(claim, self.initial_text_field)?
        };
        if matches!(
            self.profile_key,
            MAIN_CHAT_PROFILE_KEY | TASK_EXECUTION_PROFILE_KEY
        ) {
            work_guidance::attach(
                &claim.run.input,
                self.profile_key == MAIN_CHAT_PROFILE_KEY,
                &mut capabilities.prefixed_input_items,
                &mut current_input_items,
            );
        }
        if transient.model_config.supports_images == Some(false) {
            // Do not let an image-producing tool turn a text-only model request
            // into an invalid gateway call or imply that this model saw pixels.
            for item in &mut current_input_items {
                if let Some(parts) = item.get_mut("content").and_then(Value::as_array_mut) {
                    parts.retain(|part| {
                        !matches!(
                            part.get("type").and_then(Value::as_str),
                            Some("input_image" | "image_url")
                        )
                    });
                    if parts.is_empty() {
                        parts.push(json!({"type":"input_text", "text":"Image input withheld: the configured model does not support images."}));
                    }
                }
            }
            capabilities.prefixed_input_items.push(message_item("system", Value::String(
                "[Model image capability] This Run's configured model explicitly does not support images. Image parts are not sent to this model. For image-dependent work, explain this specific limitation and ask for an image-capable model or an authorized OCR alternative. Do not claim to have seen an image or create a Task merely to bypass this limitation.".into()
            )));
        }
        if let Some(context) = task_graph_context_item(&claim.run.input, self.profile_key) {
            capabilities.prefixed_input_items.push(context);
        }
        if self.profile_key == TASK_EXECUTION_PROFILE_KEY {
            if let Some(original) = direct_task_original(&claim.run.input) {
                // The original request predates any later corrections. Never
                // restore it as a new instruction after a pending follow-up.
                if let Some(index) =
                    missing_context_after_compaction(&current_input_items, "task_original_message")
                {
                    current_input_items.insert(index + 1, original.clone());
                }
                capabilities.prefixed_input_items.push(original);
                restore_work_sources(&mut current_input_items, &claim.run.input);
            }
        }
        if let Some(contract) = task_acceptance_contract_item(&claim.run.input, self.profile_key) {
            // Responses history normally retains the original prefix. Provider compaction
            // replaces that history, so restore the exact Host-owned contract once after the
            // latest compaction instead of relying on a lossy summary.
            reassert_after_latest_compaction(
                &mut current_input_items,
                &contract,
                "task_acceptance_contract",
            );
            capabilities.prefixed_input_items.push(contract);
        }
        if self.profile_key == TASK_EXECUTION_PROFILE_KEY {
            if needs_context_after_compaction(&current_input_items, "task_resume_progress") {
                if let Some(runtime) = &self.local_context_runtime {
                    match task_resume_progress(runtime, claim).await {
                        Ok(Some(progress)) => reassert_after_latest_compaction(
                            &mut current_input_items,
                            &progress,
                            "task_resume_progress",
                        ),
                        Ok(None) => {}
                        Err(error) => tracing::warn!(
                            run_id = %claim.run.run_id,
                            %error,
                            "could not restore task progress after compaction"
                        ),
                    }
                }
            }
            capabilities.prefixed_input_items.push(message_item(
                "system",
                Value::String(json!({
                    "type": "task_run_convergence_contract",
                    "guidance": "Keep this Run compact. Reuse successful file reads and capability discovery already returned in this Run unless a later mutation invalidated them. Finish necessary reads and decide the change before opening an edit session; batch related files in one session and commit once per logical change. Reopen a committed file only for new evidence or a concrete verification failure. Use process_wait for a waitable long-running process; use polling only for incremental logs or interaction. If a tool returns duplicate_call_refused, summarize confirmed facts, remaining acceptance checks, and the next different minimal operation instead of retrying unchanged arguments."
                }).to_string()),
            ));
            if let Some(verification_contract) = claim
                .run
                .input
                .get("verification_contract")
                .filter(|value| !value.is_null())
            {
                capabilities.prefixed_input_items.push(message_item(
                    "system",
                    Value::String(json!({
                        "type": "task_verification_contract",
                        "verification_contract": verification_contract,
                        "guidance": "Use this task verification plan as context. Report the checks you performed, their evidence and any limits."
                    }).to_string()),
                ));
            }
            if let Some(selected_plugins) = claim
                .run
                .input
                .pointer("/tool_options/plugin_hints")
                .and_then(Value::as_array)
                .filter(|plugins| !plugins.is_empty())
            {
                // Selection freezes tool scope, not a new output requirement. Repeat the
                // distinction after truncation: research tools need not produce artifacts,
                // while a deliverable explicitly requested in a Plugin still belongs there.
                capabilities.prefixed_input_items.push(message_item(
                    "system",
                    Value::String(
                        json!({
                            "type": "task_selected_plugin_contract",
                            "selected_plugins": selected_plugins,
                            "completion_basis": "task_objective_and_acceptance_criteria",
                            "guidance": "Use the selected Plugins for their stated purpose; discover, describe, activate, and invoke the relevant tools. Tool selection does not add deliverables to the Task. Determine completion from the objective, expected_outputs, and acceptance_criteria. For example, a browser used to research a text report supplies evidence; it does not make a persisted screenshot mandatory. If the Task permits HTTP fallback, a failed browser call does not prevent success when that fallback actually satisfies the criteria; disclose the failure and any visual evidence limits. In contrast, if the Task requests a screenshot or a document persisted in a selected Plugin, create and verify that deliverable there; prose, Notepad, an unrelated successful tool call, or an ordinary file cannot substitute for it. Report blocked only when an actual required outcome remains unmet and needs external action, not merely because an optional tool or artifact failed."
                        })
                        .to_string(),
                    ),
                ));
            }
        }
        if self.profile_key == MAIN_CHAT_PROFILE_KEY {
            let attachment_catalog = if let (Some(runtime), Some(conversation_id)) = (
                self.local_context_runtime.as_ref(),
                claim
                    .run
                    .input
                    .get("conversation_id")
                    .and_then(Value::as_str),
            ) {
                runtime
                    .recent_conversation_attachments(&claim.run.owner_user_id, conversation_id)
                    .await
                    .map_err(|error| error.to_string())?
                    .into_iter()
                    .map(|attachment| {
                        json!({
                            "attachment_id": attachment.attachment_id,
                            "turn_id": attachment.turn_id,
                            "display_name": attachment.display_name,
                            "media_type": attachment.media_type,
                            "byte_size": attachment.byte_size,
                            "sha256": attachment.sha256,
                            "authorized_local_ref": attachment.authorized_local_ref,
                        })
                    })
                    .collect::<Vec<_>>()
            } else {
                Vec::new()
            };
            capabilities.prefixed_input_items.push(message_item(
                "system",
                Value::String(
                    json!({
                        "type": "task_context_compilation_contract",
                        "guidance": "When delegating work, pass a self-contained objective, relevant facts, user requirements, and any explicitly requested checks. Use structured dependencies for phases that must wait. Select only necessary attachments using the authorized references. Include scope and a concise user-facing description when useful. Keep credentials and raw attachment data out of Task arguments.",
                        "available_attachments": attachment_catalog,
                        "attachment_catalog_scope": "recent_source_conversation_history",
                    })
                    .to_string(),
                ),
            ));
            capabilities.prefixed_input_items.push(message_item(
                "system",
                Value::String(
                    json!({
                        "type": "current_task_status_contract",
                        "guidance": "Conversation text and retained Memory are historical evidence, not authoritative current Task state. Before answering any question about what a Task is doing now, whether it completed, failed, blocked, was cancelled, or was replaced, call get_task or list_tasks. get_task resolves a historical id through its replacement chain; report current_tasks as the current state."
                    })
                    .to_string(),
                ),
            ));
            if let Some(selection) = claim.run.input.get("explicit_capability_selection") {
                let kind = selection.get("kind").and_then(Value::as_str);
                let contract = match kind {
                    Some("plugin") => Some(json!({
                        "type": "user_selected_capability_contract",
                        "selection": selection,
                        "required_capability": "selected_plugin",
                        "completion_basis": "task_objective_and_acceptance_criteria",
                        "guidance": "The user selected this Plugin for the request. Use the selected capability when it applies to the requested work."
                    })),
                    Some("requirement_survey") => Some(json!({
                        "type": "user_selected_capability_contract",
                        "selection": selection,
                        "delivery_route": "requirement_survey_direct",
                        "guidance": "The user explicitly selected Requirement Survey in the composer. Activate the requirement-discovery Skill and call requirement_survey_create directly in Main Chat. Do not create a survey placeholder Task and do not dispatch dependent work before the submitted answers and confirmed proposal."
                    })),
                    _ => None,
                };
                if let Some(contract) = contract {
                    capabilities
                        .prefixed_input_items
                        .push(message_item("system", Value::String(contract.to_string())));
                }
            }
        }
        if self.profile_key == TASK_EXECUTION_PROFILE_KEY {
            let direct = claim.run.input.get("agent_direct_room_id").is_some();
            if direct || claim.run.input.get("team_executor_context").is_some() {
                let agent_runtime = message_item(
                    "system",
                    Value::String(json!({
                        "type": "agent_task_runtime",
                        "method_selection": "Use the human request and actual project requirements to distinguish required outcomes from the agent's proposed means. Prior plans, receipts and retry suggestions do not impose new requirements. Distinguish testing a target, assessing release readiness and deploying. Apply approval requirements to the actual operation they govern. When a chosen approach lacks a dependency, search by the outstanding action, inspect authorized alternatives and switch methods in this run. A working tool is evidence only for the action verified. Preserve precise user constraints, scope, privacy and safety.",
                        "guidance": "The initial plan can be revised during execution. Search the live capability catalog with capability_search for tools you need even when plugin_hints is empty, including browser access to pages, settings and login flows. Describe and use available tools yourself. Before asking the user, resolve internal tool, build and setup issues and continue all independent work. Recheck current state and avoid replaying uncertain changes. Only ask for a specific user-only action or decision. Prior task prompts and retry notes may describe obsolete tool limitations. Respect the user's scope.",
                        "terminal": if direct && claim.run.input.get("project_id").and_then(Value::as_str).is_some_and(|id| !id.is_empty()) {
                            work_guidance::project_docker(&claim.run.input)
                        } else { "" }
                    }).to_string()),
                );
                reassert_after_latest_compaction(
                    &mut current_input_items,
                    &agent_runtime,
                    "agent_task_runtime",
                );
                // The runtime treats assistant items in current_input_items as
                // saved history and skips prefix and memory. An initial task
                // assignment and early guidance are fresh context, not history.
                if direct
                    && claim.run.checkpoint.get("response").is_none()
                    && claim.run.checkpoint.get("retry_input_items").is_none()
                    && claim.run.input.get("input_items").is_none()
                    && current_input_items
                        .iter()
                        .any(|item| item["role"] == "assistant")
                {
                    capabilities
                        .prefixed_input_items
                        .append(&mut current_input_items);
                    current_input_items.push(agent_runtime);
                } else {
                    capabilities.prefixed_input_items.push(agent_runtime);
                }
            }
            if let Some(notes) = claim
                .run
                .input
                .get("delivery_revisions")
                .and_then(Value::as_array)
            {
                let revision = message_item("user", Value::String(json!({
                    "type": "delivery_revision",
                    "requirement_version": claim.run.input.get("requirement_version"),
                    "changes_in_order": notes,
                    "completed_effects": claim.run.input.get("completed_effects"),
                    "guidance": "Apply the user's changes in order. Later changes take precedence over earlier plans. Verify completed actions without repeating them. If a side effect cannot be verified, stop and ask for review."
                }).to_string()));
                reassert_after_latest_compaction(
                    &mut current_input_items,
                    &revision,
                    "delivery_revision",
                );
                capabilities.prefixed_input_items.push(revision);
            }
            if let Some(instructions) = claim
                .run
                .input
                .get("retry_instructions")
                .and_then(Value::as_array)
                .filter(|instructions| !instructions.is_empty())
            {
                let context = if direct {
                    // Keep earlier corrections and boundaries available without presenting
                    // superseded execution plans as new imperatives on every retry.
                    let (history, current) = instructions.split_at(instructions.len() - 1);
                    json!({
                        "type": "task_retry_context",
                        "origin": "task_retry",
                        "scope": "current_task",
                        "instructions": current,
                        "prior_attempts": history,
                        "fresh_evidence_required": true,
                        "guidance": "Apply the latest update within the original scope. Treat prior_attempts as history. Preserve explicit user corrections, stop instructions, project rules and authorization boundaries. Earlier methods and assumptions do not restrict your options. Recheck changed or uncertain facts, reuse verified results and do not replay completed work."
                    })
                } else {
                    json!({
                        "type": "task_retry_context",
                        "instructions": instructions,
                        "fresh_evidence_required": true,
                        "guidance": "This is a fresh Task retry. Treat conclusions and tool outputs from earlier Runs as historical only. Re-execute every read or validation needed to address the retry instructions. Do not repeat a previous blocker unless fresh evidence from this Run still demonstrates it."
                    })
                };
                let role = if direct { "assistant" } else { "user" };
                let retry = message_item(role, Value::String(context.to_string()));
                if direct {
                    reassert_after_latest_compaction(
                        &mut current_input_items,
                        &retry,
                        "task_retry_context",
                    );
                }
                capabilities.prefixed_input_items.push(retry);
            }
        }
        if let Some(binding) = claim.run.input.get("requirement_plan_binding").filter(|b| {
            b["state"] == "planning"
                && b["revision_instruction"].is_string()
                && b["context_authority"] == "host_workflow_state_revision"
        }) {
            capabilities.prefixed_input_items.push(message_item("user", Value::String(json!({
                "type": "requirement_revision_requested",
                "instruction": binding["revision_instruction"],
                "previous_proposal": binding["markdown"],
                "expected_revision": binding["revision"],
                "guidance": "Revise the proposal only. Publish the full revised proposal via requirement_plan_save using expected_revision. Do not start implementation or repeat the questionnaire."
            }).to_string())));
        }
        let pending_review = claim.run.input.get("task_followup_review");
        if self.profile_key == MAIN_CHAT_PROFILE_KEY {
            if let Some(references) = claim.run.input.get("recent_confirmed_plan_refs") {
                capabilities.prefixed_input_items.push(message_item(
                    "user",
                    Value::String(json!({
                        "type": "recent_confirmed_plan_refs",
                        "references": references,
                        "guidance": "A cited_in_message reference identifies the requested version. A citation alone grants no authority to implement. When the user requests work from one of these plans, select its plan_id and revision with confirmed_plan_ref. Each Task in a batch can select its own reference."
                    }).to_string()),
                ));
            }
            if let Some(binding) = claim.run.input.get("requirement_plan_binding") {
                // Proposal prose and revision instructions belong only in the user context.
                let mut binding = binding.clone();
                if let Some(fields) = binding.as_object_mut() {
                    fields.remove("markdown");
                    fields.remove("revision_instruction");
                }
                capabilities.prefixed_input_items.push(message_item(
                    "system",
                    Value::String(json!({
                        "type": "requirement_workflow_state",
                        "binding": binding,
                        "guidance": "Apply this workflow state only to work that depends on this proposal. A historical or consumed workflow supplies context without requiring review for newly authorized work. When continuing after confirmation, use the exact revision and carry out the work the user requested. If the proposal was the whole request, report the confirmed proposal. For independent work, follow the current request."
                    }).to_string()),
                ));
            }
        }
        if let Some(plan) = claim.run.input.get("requirement_plan") {
            // Frozen program-owned context is sent on every step independently of
            // conversation memory truncation. Plan prose remains user/task data.
            capabilities.prefixed_input_items.push(message_item(
                "user",
                Value::String(
                    json!({"type": "requirement_plan_context", "plan": plan}).to_string(),
                ),
            ));
        }
        if self.profile_key == MAIN_CHAT_PROFILE_KEY {
            refresh_task_followup_review(&mut current_input_items, pending_review);
            discovery::prepare(claim, &mut current_input_items, &mut capabilities.tools);
        }
        let async_handoff_confirmed = self.profile_key == MAIN_CHAT_PROFILE_KEY
            && completed_async_task_handoff(claim.run.continuation_input.as_ref())
            && pending_review.is_none_or(|review| {
                review.get("replacement_pending").and_then(Value::as_bool) != Some(true)
            })
            && !claim.run.continuation_input.as_ref().is_some_and(|value| {
                value
                    .get("guidance")
                    .and_then(Value::as_array)
                    .is_some_and(|items| !items.is_empty())
            });
        if async_handoff_confirmed {
            // Preserve the former server Task Runner boundary exactly: after the
            // explicit handoff succeeds, Main Chat gets one tool-free response
            // whose only job is to acknowledge that work has started. Task
            // results arrive later through the normal per-Task callbacks.
            capabilities.tools.clear();
            current_input_items.push(message_item(
                "system",
                Value::String(
                    json!({"type": "continued_work_accepted", "accepted": true}).to_string(),
                ),
            ));
        }
        let mut memory = self
            .memory_source_id
            .as_deref()
            .map(|source_id| memory_plan(claim, source_id, self.initial_text_field))
            .transpose()?;
        if let Some(memory) = &mut memory {
            memory.scope.model_capability_revision =
                transient.model_config.model_capability_revision.clone();
            let available = transient
                .model_config
                .context_window_tokens
                .saturating_sub(transient.model_config.output_reserve_tokens);
            let available = if transient.model_config.provider_managed_limits
                && transient.model_config.context_window_tokens == 0
            {
                chatos_local_agent_protocol::MAX_DEVICE_COMPOSE_TOKENS
            } else {
                available
            };
            memory.scope.policy = Some(ComposeContextPolicy {
                max_memory_tokens: available,
                max_recent_record_tokens: available,
                max_thread_summary_tokens: available,
                max_project_memory_tokens: available,
                max_agent_memory_tokens: available,
            });
        }
        let conversation_id = memory
            .as_ref()
            .map(|memory| memory.thread_id.clone())
            .unwrap_or_else(|| claim.run.owner_entity_id.clone());
        let conversation_turn_id = memory
            .as_ref()
            .map(|memory| memory.turn_id.clone())
            .unwrap_or_else(|| claim.run.run_id.clone());
        let mut spec = RuntimeTurnSpec::new(transient.model_config, conversation_id)
            .with_conversation_turn_id(conversation_turn_id)
            .with_prefixed_input_items(capabilities.prefixed_input_items)
            .with_current_input_items(current_input_items)
            .with_tools(capabilities.tools);
        if let Some(memory) = &memory {
            spec = spec
                .with_memory_scope(Some(memory.scope.clone()))
                .with_record_options(memory.record_options.clone())
                .with_user_record(memory.user_record.clone());
        }
        let request = spec.into_contextual_turn_request();
        Ok(PreparedLocalAiStep {
            runner: transient.runner,
            request,
            reason,
            external_tool_results: memory
                .map(|memory| memory.external_tool_results)
                .unwrap_or_default(),
        })
    }
}

fn refresh_task_followup_review(items: &mut Vec<Value>, review: Option<&Value>) {
    // Older checkpoints can include a repair prompt from a formerly required
    // review. Its constraint has ended, or belongs to a previous replacement.
    let waiting_for_replacement =
        review.is_some_and(|review| review["replacement_pending"] == true);
    items.retain(|item| {
        if item["role"] != "system" {
            return true;
        }
        let text = item["content"].as_str().unwrap_or_default();
        !text.starts_with("[Task Follow-up Review Required]\n")
            && !text.starts_with("[Task Replacement Required]\n")
    });
    let is_review = |item: &Value| {
        item["role"] == "system" && message_has_json_type(item, "task_followup_review")
    };
    let last_compaction = items.iter().rposition(|item| item["type"] == "compaction");
    let has_previous_review = items.iter().any(is_review);
    if review.is_none() && !has_previous_review && last_compaction.is_none() {
        return;
    }
    let mut state = review.cloned().unwrap_or_else(|| {
        json!({"type":"task_followup_review", "pending":false, "replacement_pending":false, "tasks":[]})
    });
    state["context_authority"] = json!("current_run");
    state["supersedes_all_prior_task_followup_reviews"] = json!(true);
    state["guidance"] = if waiting_for_replacement {
        json!("Create the requested replacement using supersedes_task_ids for the held Tasks it replaces. Apply other follow-up decisions only to affected Tasks, and use the creation tools directly for independent work.")
    } else if state["pending"] == true {
        json!("These are current Task candidates. Apply decisions for the existing Tasks affected by the latest request. For independent work use the creation tools directly, and for status use list_tasks or get_task. Candidates continue with their existing scope unless held or stopped.")
    } else {
        json!("No Task is awaiting a review decision or replacement. Create the remaining work the user authorized using the available Task creation tools. Released Tasks can continue with their existing scope.")
    };
    let snapshot = message_item("system", Value::String(state.to_string()));
    let mut matching = items.iter().enumerate().filter(|(_, item)| is_review(item));
    if let Some((index, previous)) = matching.next() {
        if previous == &snapshot
            && last_compaction.is_none_or(|compaction| index > compaction)
            && matching.next().is_none()
        {
            return;
        }
    }
    // The runtime replays durable history without its freshly built prefix.
    // Replace only Host review metadata in the outgoing request. Keep tool pairs intact.
    items.retain(|item| !is_review(item));
    items.push(snapshot);
}

fn task_graph_context_item(input: &Value, profile_key: &str) -> Option<Value> {
    let context = (profile_key == TASK_EXECUTION_PROFILE_KEY)
        .then(|| input.get("task_graph_context"))
        .flatten()?;
    Some(message_item(
        "system",
        Value::String(
            json!({
                "type": "task_graph_context",
                "context": context,
                "guidance": "Use this context only to understand the shared goal, decomposition, dependencies, and sibling Task boundaries. It does not expand the current Task's objective, write scope, capabilities, or requirement_refs. Do not duplicate a sibling Task's responsibility. Sibling objectives and statuses are coordination metadata, not verified delivery evidence; only resolved_prerequisites may be reused as delivered results."
            })
            .to_string(),
        ),
    ))
}

fn direct_task_original(input: &Value) -> Option<Value> {
    input["agent_direct_message_id"].as_str()?;
    let text = input["source_user_message"].as_str()?;
    let sender = input["source_sender_kind"].as_str().unwrap_or("unknown");
    let role = if sender == "human" {
        "user"
    } else {
        "assistant"
    };
    Some(message_item(
        role,
        Value::String(
            json!({
                "type": "task_original_message", "sender_kind": sender, "content": text
            })
            .to_string(),
        ),
    ))
}

fn restore_work_sources(items: &mut Vec<Value>, input: &Value) {
    let Some(updates) = input["agent_work_updates"].as_array() else {
        return;
    };
    let Some(compact) = items.iter().rposition(|item| item["type"] == "compaction") else {
        return;
    };
    let Some(original) = items[compact + 1..]
        .iter()
        .position(|item| message_has_json_type(item, "task_original_message"))
    else {
        return;
    };
    let mut position = compact + 2 + original;
    for update in updates {
        let role = match update["sender_kind"].as_str() {
            Some("human") => "user",
            Some("agent") => "assistant",
            _ => continue,
        };
        let Some(text) = update["content"].as_str() else {
            continue;
        };
        let source = message_item(role, Value::String(json!({
            "type":"task_source_message", "sender_kind":update["sender_kind"], "content":text
        }).to_string()));
        if let Some(offset) = items[position..].iter().position(|item| *item == source) {
            position += offset + 1;
        } else {
            items.insert(position, source);
            position += 1;
        }
    }
}

fn task_acceptance_contract_item(input: &Value, profile_key: &str) -> Option<Value> {
    (profile_key == TASK_EXECUTION_PROFILE_KEY
        && input
            .get("acceptance_report_version")
            .and_then(Value::as_u64)
            == Some(1))
    .then(|| {
        let mut contract = json!({
            "type":"task_acceptance_contract",
            "acceptance_report_version":1,
            "expected_outputs":input.get("expected_outputs"),
            "acceptance_criteria":input.get("acceptance_criteria"),
            "acceptance_criteria_grounded":input.get("acceptance_criteria_grounded"),
            "final_response_max_chars":input.get("final_response_max_chars"),
            "source_user_message":input.get("source_user_message"),
            "requirements":input.get("requirements"),
            "requirement_refs":input.get("requirement_refs"),
            "unassigned_requirement_refs":input.get("unassigned_requirement_refs"),
            "guidance": "Work within the authorized scope. Use the objective, requested outputs, checks, and source conversation as context. Decide what has been delivered from actual evidence, and report any gaps or uncertainty in your final response."
        });
        // Direct tasks are delegated by the receiving agent. Preserve the
        // original sender independently of the agent's plan and checks.
        if input["agent_direct_message_id"].is_string() {
            contract["source_user_message"] = Value::Null;
            if let Some(work) = input.get("agent_work") {
                contract["agent_work"] = work.clone();
            }
            if let Some(handoff) = input.get("agent_handoff") {
                contract["prior_execution"] = handoff.clone();
            }
            if let Some(path) = input.get("terminal_directory") {
                contract["terminal_directory"] = path.clone();
            }
            contract["agent_assignment"] = json!({
                "origin": "agent",
                "objective": input.get("objective"),
                "suggested_method": input.get("agent_suggested_method"),
                "acceptance_criteria": contract["acceptance_criteria"].take(),
            });
            return message_item("assistant", Value::String(contract.to_string()));
        }
        message_item("user", Value::String(contract.to_string()))
    })
}

fn needs_context_after_compaction(items: &[Value], context_type: &str) -> bool {
    missing_context_after_compaction(items, context_type).is_some()
}

fn missing_context_after_compaction(items: &[Value], context_type: &str) -> Option<usize> {
    let compaction_index = items
        .iter()
        .rposition(|item| item.get("type").and_then(Value::as_str) == Some("compaction"))?;
    (!items[compaction_index + 1..]
        .iter()
        .any(|item| message_has_json_type(item, context_type)))
    .then_some(compaction_index)
}

fn reassert_after_latest_compaction(items: &mut Vec<Value>, contract: &Value, contract_type: &str) {
    if needs_context_after_compaction(items, contract_type) {
        items.push(contract.clone());
    }
}

fn message_has_json_type(item: &Value, expected: &str) -> bool {
    item.get("content")
        .and_then(Value::as_str)
        .and_then(|content| serde_json::from_str::<Value>(content).ok())
        .is_some_and(|content| content.get("type").and_then(Value::as_str) == Some(expected))
}
