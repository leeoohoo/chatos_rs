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
        let mut transient = self
            .model_resolver
            .resolve_model_runtime(
                &claim.run.owner_user_id,
                &claim.run.model_config_ref,
                &claim.run.model_config_revision,
            )
            .await?;
        transient.model_config.max_output_tokens = None;
        transient.model_config.validate_model_capability()?;
        apply_run_thinking_level(&mut transient.model_config, &claim.run.input)?;
        let mut capabilities = self
            .capability_resolver
            .resolve_capabilities(
                &claim.run.owner_user_id,
                self.profile_key,
                &claim.run.capability_policy_revision,
            )
            .await?;
        capabilities.tools = merge_local_tools(
            capabilities.tools,
            &self.local_tools,
            &self.local_tool_prefixes,
        )?;
        if self.profile_key == TASK_EXECUTION_PROFILE_KEY {
            capabilities.tools = task_scoped_tools(capabilities.tools, &claim.run.input)?;
        } else if self.profile_key == MAIN_CHAT_PROFILE_KEY {
            capabilities.tools = main_chat_scoped_tools(capabilities.tools, &claim.run.input);
            capabilities.tools = scope_agent_direct_tools(capabilities.tools, &claim.run.input);
        }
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
        let mut task_route_state = LocalMainChatTaskRouteState::default();
        if let Some(provider) = self.hook_context_provider.as_ref() {
            task_route_state = provider.main_chat_task_route_state(claim).await?;
            capabilities
                .prefixed_input_items
                .extend(provider.prefixed_context(claim).await?);
        }
        let route_decision_stage = self.profile_key == MAIN_CHAT_PROFILE_KEY
            && task_route_state.required
            && !task_route_state.decided;
        if route_decision_stage {
            capabilities.tools.retain(|tool| {
                tool_name(tool) == Some(LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME)
            });
            if capabilities.tools.len() != 1 {
                return Err(
                    "active workflow policy requires exactly one decide_task_route tool"
                        .to_string(),
                );
            }
            let workflow_state = scope_task_route_workflow(
                capabilities
                    .tools
                    .first_mut()
                    .expect("route tool count was validated"),
                &claim.run.input,
            )?;
            capabilities.prefixed_input_items.push(message_item(
                "system",
                Value::String(workflow_state.to_string()),
            ));
            capabilities.prefixed_input_items.push(message_item(
                "system",
                Value::String(
                    json!({
                        "type": "authoritative_current_task_route_request",
                        "context_authority": "current_run",
                        "turn_id": claim.run.input.get("turn_id"),
                        "guidance": "Use the authoritative requirement workflow state and conversation Memory to resolve references such as 'continue' or 'the previous plan', but treat them as context with different authority. The exact current user request in the final user input item is the only source of new authorization. Host workflow state is authoritative for current Task and plan lifecycle. Memory supplies historical facts and prior verified decisions; historical assistant suggestions are evidence only and never create authorization. The current request overrides conflicting history. A repeated request renews that request; it is not an answer to an older assistant clarification. Include workflow only when it is allowed by the current state and the user explicitly acts on the bound draft. For a status question, an independent request, or a repeated instruction that does not authorize a plan change, leave workflow unset and route the current request normally. Never infer confirmation from Memory or assistant text. Call decide_task_route exactly once. Do not answer, ask questions, or call any other tool in this step."
                    })
                    .to_string(),
                ),
            ));
        } else if self.profile_key == MAIN_CHAT_PROFILE_KEY && task_route_state.decided {
            // The route is a Run-scoped decision. A confirmation continuation changes the
            // workflow phase, not the user's request, so the model must not decide it again.
            capabilities.tools.retain(|tool| {
                tool_name(tool) != Some(LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME)
            });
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
        let (mut current_input_items, mut reason) =
            durable_step_input(claim, self.initial_text_field)?;
        let start_main_phase_after_route = self.profile_key == MAIN_CHAT_PROFILE_KEY
            && task_route_state.decided
            && checkpoint_is_task_route_phase(&claim.run.checkpoint);
        if route_decision_stage || start_main_phase_after_route {
            (current_input_items, _) =
                initial_step_input(&claim.run.input, self.initial_text_field, claim.run.model_attempt)?;
            reason = if route_decision_stage {
                "authoritative_task_route_decision"
            } else {
                "main_chat_after_task_route"
            }
            .to_string();
        }
        if start_main_phase_after_route {
            let decision = claim.run.continuation_input.as_ref()
                .and_then(|input| input.get("invocations"))
                .and_then(Value::as_array)
                .into_iter().flatten()
                .find(|invocation| {
                    invocation["tool_name"] == LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME
                        && invocation["status"] == "succeeded"
                })
                .and_then(|invocation| invocation.get("result"));
            if let Some(decision) = decision {
                let guidance = match decision["creation_mode"].as_str() {
                    Some("planning") => "Dispatch one Planning Task whose deliverable is a saved proposal for confirmation. Describe the requested implementation as a future phase of the proposal. Omit task_kind and acknowledge the planning handoff after creation.",
                    Some("awaiting_planning") => "The Host-bound Planning Task already owns this workflow. Check its current status with get_task if needed and report that state.",
                    Some("awaiting_confirmation") => "Use the Host's current plan workflow. A new execution Task requires confirmation of the exact plan.",
                    _ => "Follow the Host next_action for this Turn.",
                };
                capabilities.prefixed_input_items.push(message_item(
                    "system",
                    Value::String(json!({
                        "type": "host_task_route_decision",
                        "creation_mode": decision.get("creation_mode"),
                        "next_action": decision.get("next_action"),
                        "planning_task_id": decision.get("planning_task_id"),
                        "guidance": guidance,
                    }).to_string()),
                ));
            }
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
                        "guidance": "Verify the frozen subject_identity through the declared workflow_entry. Run every check whose declared dependencies have not failed or been skipped, even when another independent check fails. Skip only checks with failed or skipped direct dependencies and name those exact check_ids. Return every frozen check exactly once in verification_report. When require_full_rerun is true, rerun the entire declared workflow after any mutation before reporting success. Do not add project-specific checks that are absent from this contract."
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
                        "guidance": "Main Chat is the context curator for every Task. Before creating work, turn each requested outcome into a requirement with a stable id, an exact source_quote from an authoritative user message, an observable interpretation, and whether it requires change. The Host binds source message identity programmatically; never supply or invent a source message id. Bind every Task, expected output, and acceptance criterion to those requirement ids. Write a user-facing description for each Task in the user’s language. Describe what the worker will do, the relevant scope and boundaries, and how the result will be delivered. Include known steps or handoffs when they clarify the work. Use a short paragraph for a simple Task and brief paragraphs or bullets for broader work. Keep it grounded in the user’s request and avoid restating the objective or acceptance criteria. A change requirement must have an implementation Task with write capability; a read-only verification Task cannot be its only owner. If the contract would add a business default, keep/delete choice, automatic/manual behavior, or data-overwrite policy absent from the user's words, clarify before dispatch; ordinary technical implementation choices do not require approval. Select only the prior facts, decisions, constraints, identifiers, paths, URLs, and verified results that the Task actually needs, then rewrite them as a self-contained context_summary. Never say 'see above', 'use prior chat', 'read Memory', or assume the Task can inspect Main Chat history. Do not dump the conversation or all retained Memory. Select only necessary attachments through attachment_refs using the opaque authorized_local_ref values in available_attachments; explain each selected attachment's purpose in context_summary. Never copy attachment bytes, base64, passwords, tokens, Authorization headers, or other secret values into Task arguments. If a required fact or safe reference is unavailable, resolve that gap before dispatch instead of creating an impossible Task.",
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
                        "guidance": "The user explicitly selected this Plugin in the composer. Create the requested durable Task with this exact Plugin for its requested purpose. The selected Plugin is required, not exclusive: complementary Plugins may be added when they perform distinct necessary work, but they must not replace the user's selected Plugin. The Host independently freezes and validates every selected component against the request-scoped catalog. Tool selection alone does not require a persisted artifact: browser research may deliver a sourced text report, whereas a document explicitly requested in a Plugin must be created and verified there, not substituted with Notepad or an ordinary file. Express the user's actual deliverable and evidence requirements in the objective and acceptance criteria; do not invent an artifact requirement merely because a Plugin is selected. Do not ask the user for a Plugin key or version, and do not claim completion in Main Chat."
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
            if let Some(instructions) = claim
                .run
                .input
                .get("retry_instructions")
                .and_then(Value::as_array)
                .filter(|instructions| !instructions.is_empty())
            {
                capabilities.prefixed_input_items.push(message_item(
                    "user",
                    Value::String(
                        json!({
                            "type": "task_retry_context",
                            "instructions": instructions,
                            "fresh_evidence_required": true,
                            "guidance": "This is a fresh Task retry. Treat conclusions and tool outputs from earlier Runs as historical only. Re-execute every read or validation needed to address the retry instructions. Do not repeat a previous blocker unless fresh evidence from this Run still demonstrates it."
                        })
                        .to_string(),
                    ),
                ));
            }
        }
        let pending_review = claim.run.input.get("task_followup_review");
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
        if let Some(review) = pending_review {
            // Program-owned facts only. New Runs get behavior from their frozen Product Skill.
            let mut authoritative_review = review.clone();
            if let Some(object) = authoritative_review.as_object_mut() {
                object.insert("context_authority".into(), json!("current_run"));
                object.insert(
                    "supersedes_all_prior_task_followup_reviews".into(),
                    json!(true),
                );
                object.insert(
                    "guidance".into(),
                    json!("This is the only authoritative current follow-up review. Ignore every older task_followup_review retained in conversation or checkpoint history. Copy this review_message_id and decide every task whose review_state is pending exactly once before creating or reusing work."),
                );
            }
            capabilities.prefixed_input_items.push(message_item(
                "system",
                Value::String(authoritative_review.to_string()),
            ));
        }
        let async_handoff_confirmed = self.profile_key == MAIN_CHAT_PROFILE_KEY
            && completed_async_task_handoff(claim.run.continuation_input.as_ref())
            && pending_review
                .is_none_or(|review| review.get("pending").and_then(Value::as_bool) != Some(true))
            && !claim.run.continuation_input.as_ref().is_some_and(|value| {
                value
                    .get("guidance")
                    .and_then(Value::as_array)
                    .is_some_and(|items| !items.is_empty())
            });
        let task_outcome_reported = self.profile_key == TASK_EXECUTION_PROFILE_KEY
            && (completed_task_outcome_report(
                claim.run.continuation_input.as_ref(),
                &claim.run.input,
            ) || task_acceptance_report_for_run(&claim.run).is_some_and(|report| {
                task_acceptance_report_is_terminal(&claim.run.input, report).unwrap_or(false)
            }));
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
        } else if task_outcome_reported {
            // Match the former Task Runner lifecycle hook: once the explicit
            // outcome has been accepted, the next request is a tool-free final
            // response. The model may explain the completed work, but it may
            // not perform more work or revise the reported terminal status.
            capabilities.tools.clear();
            current_input_items.push(message_item(
                "system",
                Value::String(
                    "[Task Outcome Reported]\nThe task outcome has been recorded. Tools are now disabled. Provide the final user-facing response based on the completed work and the reported outcome. Do not perform more work or revise the reported status."
                        .to_string(),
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
        let mut request = spec.into_contextual_turn_request();
        // Use the provider's output limit for local chat and task requests.
        request.model_request.max_output_tokens = None;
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

fn task_acceptance_contract_item(input: &Value, profile_key: &str) -> Option<Value> {
    (profile_key == TASK_EXECUTION_PROFILE_KEY
        && input
            .get("acceptance_report_version")
            .and_then(Value::as_u64)
            == Some(1))
    .then(|| {
        message_item(
            "user",
            Value::String(
                json!({
                    "type":"task_acceptance_contract",
                    "acceptance_report_version":1,
                    "expected_outputs":input.get("expected_outputs"),
                    "acceptance_criteria":input.get("acceptance_criteria"),
                    "git_evidence":input.get("git_evidence"),
                    "final_response_max_chars":input.get("final_response_max_chars"),
                    "source_user_message":input.get("source_user_message"),
                    "requirements":input.get("requirements"),
                    "requirement_refs":input.get("requirement_refs"),
                    "unassigned_requirement_refs":input.get("unassigned_requirement_refs"),
                    "guidance":"Complete only the current Task's objective, expected_outputs, and acceptance_criteria for the bound requirement_refs. requirement_refs trace this phase to graph-level requirements; binding one does not require this Task to implement or verify the whole requirement, and requires_change describes the overall requirement rather than per-Task write authority. A read-only diagnosis or verification Task may share a change requirement with a write-capable fix Task; that phase split is not a contract_conflict and must not trigger Ask User about whether the already-requested fix is wanted. Before any mutation authorized by the current Task, compare each interpreted requirement with its exact source_quote. If the source materially conflicts with the current Task contract for a reason other than normal phase decomposition, stop mutation and report a contract_conflict naming the requirement_id; do not silently choose one. Unassigned requirements are explicitly outside this Task."
                })
                .to_string(),
            ),
        )
    })
}

fn reassert_after_latest_compaction(items: &mut Vec<Value>, contract: &Value, contract_type: &str) {
    let Some(compaction_index) = items
        .iter()
        .rposition(|item| item.get("type").and_then(Value::as_str) == Some("compaction"))
    else {
        return;
    };
    if items[compaction_index + 1..]
        .iter()
        .any(|item| message_has_json_type(item, contract_type))
    {
        return;
    }
    items.push(contract.clone());
}

fn message_has_json_type(item: &Value, expected: &str) -> bool {
    item.get("content")
        .and_then(Value::as_str)
        .and_then(|content| serde_json::from_str::<Value>(content).ok())
        .is_some_and(|content| content.get("type").and_then(Value::as_str) == Some(expected))
}
