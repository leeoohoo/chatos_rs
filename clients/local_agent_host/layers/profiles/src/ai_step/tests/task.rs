fn task_claim() -> LocalAgentRunClaim {
    LocalAgentRunClaim {
        worker_id: "worker".to_string(),
        claim_token: "token".to_string(),
        memory_context_deadline_unix_ms: None,
        run: chatos_local_agent_protocol::LocalAgentRunRecord {
            run_id: "run-1".to_string(),
            owner_user_id: "user-1".to_string(),
            owner_entity_type: "task".to_string(),
            owner_entity_id: "task-1".to_string(),
            profile_key: "task_execution".to_string(),
            model_config_ref: "model-1".to_string(),
            model_config_revision: "revision-1".to_string(),
            capability_policy_revision: "policy-1".to_string(),
            input: json!({"prompt": "do the work"}),
            status: chatos_local_agent_protocol::LocalAgentRunStatus::ModelRunning,
            iteration: 1,
            model_attempt: 1,
            max_iterations: 8,
            version: 2,
            claim_token: Some("token".to_string()),
            claim_until_unix_ms: Some(20_000),
            next_attempt_at_unix_ms: None,
            pending_tool_batch: None,
            checkpoint: Value::Null,
            continuation_input: None,
            terminal_outcome: None,
            created_at_unix_ms: 1,
            updated_at_unix_ms: 2,
        },
    }
}

#[test]
fn task_delivers_a_plain_final_response_without_an_outcome_tool() {
    let mut claim = task_claim();
    claim.run.input = json!({
        "acceptance_report_version": 1,
        "acceptance_criteria": ["one check"],
        "final_response_max_chars": 1
    });
    let LocalAgentStepOutcome::Succeed { output } = reduce_ai_step_outcome_for_claim(
        AiSingleStepOutcome::Final(response(None)),
        &claim,
        10_000,
        &ConservativeToolSafetyPolicy,
    ).unwrap() else {
        panic!("a plain final response should finish the task");
    };
    assert_eq!(output["content"], "done");
    assert!(output.get("task_acceptance").is_none());
}
