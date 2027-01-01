use super::*;

#[async_trait]
impl LocalToolExecutor for LocalTaskProcessToolExecutor {
    async fn execute_tool(
        &self,
        invocation: &LocalAgentToolInvocationRecord,
    ) -> Result<LocalAgentToolOutcome, String> {
        let run = self.validate_run(&invocation.run_id).await?;
        let output = match invocation.tool_name.as_str() {
            TASK_PROCESS_RECORD_TOOL => {
                let args: RecordProcessArgs = serde_json::from_value(invocation.arguments.clone())
                    .map_err(|error| format!("invalid Task process input: {error}"))?;
                let operation = match args.operation {
                    ProcessOperation::Append => "append",
                    ProcessOperation::Replace => "replace",
                    ProcessOperation::Clear => "clear",
                };
                let heading = normalized(args.heading, 240, "heading")?;
                let content = normalized(args.content, PROCESS_ENTRY_MAX_CHARS, "content")?;
                json!({
                    "recorded": true,
                    "operation": operation,
                    "heading": heading,
                    "content_chars": content.as_deref().map(str::chars).map(Iterator::count).unwrap_or(0),
                    "acceptance_checks": args.acceptance_checks
                })
            }
            TASK_PROCESS_ALLOCATE_SERVICE_TOOL => {
                let args: AllocateServiceArgs =
                    serde_json::from_value(invocation.arguments.clone()).map_err(|error| {
                        format!("invalid Task service allocation input: {error}")
                    })?;
                let service_name = args.service_name.trim();
                if service_name.is_empty()
                    || service_name.len() > 64
                    || !service_name.bytes().all(|byte| {
                        byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.')
                    })
                {
                    return Err(
                        "service_name must be 1..=64 ASCII letters, digits, '.', '_' or '-'"
                            .to_string(),
                    );
                }
                if !matches!(args.scheme.as_str(), "http" | "https") {
                    return Err("scheme must be http or https".to_string());
                }
                let mut services = self
                    .services
                    .lock()
                    .map_err(|_| "Task service allocation registry is unavailable".to_string())?;
                match args.operation {
                    ServiceOperation::Allocate => {
                        let allocation = services.allocate(
                            &invocation.run_id,
                            service_name,
                            args.preferred_port,
                            &args.scheme,
                        )?;
                        json!({
                            "allocated": true,
                            "run_id": invocation.run_id,
                            "service_name": service_name,
                            "host": "127.0.0.1",
                            "port": allocation.port,
                            "service_url": format!("{}://127.0.0.1:{}", allocation.scheme, allocation.port),
                            "preferred_port": args.preferred_port,
                            "preferred_port_honored": args.preferred_port == Some(allocation.port),
                            "environment": {
                                "CHATOS_SERVICE_HOST": "127.0.0.1",
                                "CHATOS_SERVICE_PORT": allocation.port.to_string(),
                                "CHATOS_SERVICE_URL": format!("{}://127.0.0.1:{}", allocation.scheme, allocation.port)
                            }
                        })
                    }
                    ServiceOperation::Release => {
                        let released = services.release(&invocation.run_id, service_name);
                        json!({
                            "released": released.is_some(),
                            "run_id": invocation.run_id,
                            "service_name": service_name,
                            "port": released.map(|allocation| allocation.port)
                        })
                    }
                }
            }
            TASK_OUTCOME_REPORT_TOOL => {
                let args: ReportOutcomeArgs = match serde_json::from_value(
                    invocation.arguments.clone(),
                ) {
                    Ok(args) => args,
                    Err(error) => {
                        return Ok(LocalAgentToolOutcome::Failed {
                            error: format!("invalid Task outcome input: {error}"),
                            detail: json!({"phase": "task_outcome_validation", "reported": false}),
                        })
                    }
                };
                let delegated = chatos_local_agent_protocol::requires_task_outcome(&run.input);
                if delegated
                    && (args.reason.trim().is_empty()
                        || args
                            .final_response
                            .as_deref()
                            .is_none_or(|s| s.trim().is_empty())
                        || (matches!(args.result_status, ReportedResultStatus::Succeeded)
                            && args.blocker.as_ref().is_some_and(|blocker| {
                                blocker.classification != BlockerClassification::HandledLocally
                            })))
                {
                    return Ok(LocalAgentToolOutcome::Failed {
                        error: "Provide observed evidence in reason and a complete final_response. Use blocked for outstanding blockers.".into(),
                        detail: json!({"phase": "task_outcome_validation", "reported": false}),
                    });
                }
                // Older reports have no action kind. A free-text question alone
                // cannot transfer a delegated task back to the user.
                let mut final_response = args.final_response;
                let blocker = args.blocker.map(|mut blocker| {
                    if blocker.classification == BlockerClassification::UserActionRequired {
                        let missing_question = blocker
                            .user_question
                            .as_deref()
                            .is_none_or(|q| q.trim().is_empty());
                        if missing_question
                            || (delegated
                                && (blocker.user_action_kind.is_none()
                                    || blocker.evidence.trim().is_empty()))
                        {
                            blocker.classification = BlockerClassification::ReplanRequired;
                            // An ambiguous request must not authorize an automatic retry.
                            if delegated
                                && (!missing_question || blocker.user_action_kind.is_some())
                            {
                                blocker.next_method = None;
                                // Do not send the same unsupported request via the free-text reply.
                                final_response = Some(args.reason.clone());
                            }
                            blocker.user_question = None;
                        }
                    } else if delegated {
                        blocker.user_question = None;
                    }
                    if blocker.classification != BlockerClassification::UserActionRequired {
                        blocker.user_action_kind = None;
                    }
                    blocker
                });
                let reason = args.reason;
                let result_status = match args.result_status {
                    ReportedResultStatus::Succeeded => "succeeded",
                    ReportedResultStatus::Failed => "failed",
                    ReportedResultStatus::Blocked => "blocked",
                };
                json!({
                    "reported": true,
                    "result_status": result_status,
                    // Compatibility alias for already-installed clients. This is an
                    // internal result, never the Host-owned execution status.
                    "status": result_status,
                    "reason": reason,
                    "acceptance_checks": args.acceptance_checks,
                    "final_response_chars": final_response.as_ref().map(|text| text.chars().count()),
                    "final_response": final_response,
                    "verification_report": args.verification_report,
                    "blocker": blocker,
                    "acceptance_report_version": run.input.get("acceptance_report_version")
                })
            }
            tool_name => return Err(format!("unsupported Task process tool: {tool_name}")),
        };
        Ok(LocalAgentToolOutcome::Succeeded { output })
    }
}

fn normalized(
    value: Option<String>,
    maximum_chars: usize,
    field: &str,
) -> Result<Option<String>, String> {
    let value = value.map(|value| value.trim().to_string());
    let value = value.filter(|value| !value.is_empty());
    if value
        .as_deref()
        .is_some_and(|value| value.chars().count() > maximum_chars)
    {
        return Err(format!(
            "Task process {field} cannot exceed {maximum_chars} characters"
        ));
    }
    Ok(value)
}
