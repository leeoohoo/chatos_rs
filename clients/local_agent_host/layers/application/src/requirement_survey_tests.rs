// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_client_storage::PostgresClientStorage;
use chatos_local_agent_protocol::{
    CancelRunCommand, ClaimNextRunCommand, CommitStepCommand, CreateConversationCommand,
    CreateRequirementSurveyCommand, CreateRunCommand, GetRequirementSurveyCommand, HostCommand,
    HostRequestEnvelope, HostResult, ListRequirementSurveysCommand, LocalAgentRunStatus,
    LocalAgentStepOutcome, LocalAgentToolCall, LocalConversationResourceBinding,
    LocalConversationResourceKind, LocalRequirementSurveyQuestion,
    LocalRequirementSurveyResponseKind, LocalRequirementSurveyStatus,
    RemoveRequirementSurveyCommand, ResolveRequirementSurveyCommand, ResumeRunCommand,
    LOCAL_AGENT_PROTOCOL_VERSION,
};
use serde_json::json;
use std::{collections::BTreeMap, sync::Arc};

fn request(command_id: &str, command: HostCommand) -> HostRequestEnvelope {
    HostRequestEnvelope {
        protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
        command_id: command_id.to_string(),
        command,
    }
}

#[tokio::test]
async fn resolves_project_survey_and_atomically_resumes_waiting_task_run() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)));
    runtime
        .try_handle(request(
            "create-conversation",
            HostCommand::CreateConversation(CreateConversationCommand {
                conversation_id: "conversation-1".to_string(),
                owner_user_id: "user-1".to_string(),
                title: "Project".to_string(),
                resource: Some(LocalConversationResourceBinding {
                    kind: LocalConversationResourceKind::Project,
                    resource_id: "project-1".to_string(),
                }),
            }),
        ))
        .await
        .expect("conversation");
    runtime
        .try_handle(request(
            "create-run",
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-1".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "task".to_string(),
                owner_entity_id: "task-1".to_string(),
                profile_key: "task_execution".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({"source_conversation_id": "conversation-1", "prompt": "build"}),
                max_iterations: 8,
            }),
        ))
        .await
        .expect("run");
    let early = runtime
        .try_handle(request(
            "create-survey-too-early",
            HostCommand::CreateRequirementSurvey(CreateRequirementSurveyCommand {
                survey_id: "survey-too-early".to_string(),
                owner_user_id: "user-1".to_string(),
                project_resource_id: "project-1".to_string(),
                source_conversation_id: "conversation-1".to_string(),
                source_run_id: "run-1".to_string(),
                source_task_id: Some("task-1".to_string()),
                title: "Must not be created".to_string(),
                description: None,
                questions: vec![LocalRequirementSurveyQuestion {
                    question_id: "early".to_string(),
                    prompt: "Too early?".to_string(),
                    response_kind: LocalRequirementSurveyResponseKind::Boolean,
                    required: true,
                    options: Vec::new(),
                }],
            }),
        ))
        .await
        .expect_err("queued Run must not accept a survey");
    assert!(early
        .to_string()
        .contains("must be waiting_user or waiting_tool_result"));
    let claimed = runtime
        .try_handle(request(
            "claim-run",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "worker-1".to_string(),
                lease_duration_ms: 30_000,
            }),
        ))
        .await
        .expect("claim");
    let HostResult::Claim { claim: Some(claim) } = claimed else {
        panic!("expected run claim");
    };
    let mixed_batch = runtime
        .try_handle(request(
            "mixed-survey-batch",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: "run-1".to_string(),
                claim_token: claim.claim_token.clone(),
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::WaitForTool {
                    batch_id: "mixed-batch".to_string(),
                    tool_calls: vec![
                        LocalAgentToolCall {
                            call_id: "survey-call".to_string(),
                            tool_name: "requirement_survey_create".to_string(),
                            arguments: json!({"title": "Survey", "questions": []}),
                            side_effecting: true,
                            requires_approval: false,
                        },
                        LocalAgentToolCall {
                            call_id: "read-call".to_string(),
                            tool_name: "read_file".to_string(),
                            arguments: json!({"path": "README.md"}),
                            side_effecting: false,
                            requires_approval: false,
                        },
                    ],
                    checkpoint: json!({"phase": "requirements"}),
                },
            }),
        ))
        .await
        .expect_err("survey creation must be an isolated tool batch");
    assert!(mixed_batch
        .to_string()
        .contains("must be the only call in its tool batch"));
    let waiting = runtime
        .try_handle(request(
            "wait-user",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: "run-1".to_string(),
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::WaitForUser {
                    prompt: json!({"survey_id": "survey-1"}),
                    checkpoint: json!({"phase": "requirements"}),
                },
            }),
        ))
        .await
        .expect("wait for user");
    let HostResult::Run { run: waiting_run } = waiting else {
        panic!("expected waiting Run");
    };
    let question = LocalRequirementSurveyQuestion {
        question_id: "deployment".to_string(),
        prompt: "Where should this run?".to_string(),
        response_kind: LocalRequirementSurveyResponseKind::SingleChoice,
        required: true,
        options: vec!["local".to_string(), "cloud".to_string()],
    };
    runtime
        .try_handle(request(
            "create-survey",
            HostCommand::CreateRequirementSurvey(CreateRequirementSurveyCommand {
                survey_id: "survey-1".to_string(),
                owner_user_id: "user-1".to_string(),
                project_resource_id: "project-1".to_string(),
                source_conversation_id: "conversation-1".to_string(),
                source_run_id: "run-1".to_string(),
                source_task_id: Some("task-1".to_string()),
                title: "Deployment requirements".to_string(),
                description: None,
                questions: vec![question],
            }),
        ))
        .await
        .expect("survey");
    let bypass = runtime
        .try_handle(request(
            "bypass-survey",
            HostCommand::ResumeRun(ResumeRunCommand {
                owner_user_id: "user-1".to_string(),
                run_id: "run-1".to_string(),
                expected_version: waiting_run.version,
                expected_status: LocalAgentRunStatus::WaitingUser,
                reason: "bypass structured answers".to_string(),
                input: json!({"answer": "local"}),
            }),
        ))
        .await
        .expect_err("generic resume must not bypass an open survey");
    assert!(bypass
        .to_string()
        .contains("must be resumed by resolving requirement survey survey-1"));
    let duplicate = runtime
        .try_handle(request(
            "create-second-survey",
            HostCommand::CreateRequirementSurvey(CreateRequirementSurveyCommand {
                survey_id: "survey-2".to_string(),
                owner_user_id: "user-1".to_string(),
                project_resource_id: "project-1".to_string(),
                source_conversation_id: "conversation-1".to_string(),
                source_run_id: "run-1".to_string(),
                source_task_id: Some("task-1".to_string()),
                title: "Duplicate requirements".to_string(),
                description: None,
                questions: vec![LocalRequirementSurveyQuestion {
                    question_id: "duplicate".to_string(),
                    prompt: "This survey must not be created".to_string(),
                    response_kind: LocalRequirementSurveyResponseKind::Boolean,
                    required: true,
                    options: Vec::new(),
                }],
            }),
        ))
        .await
        .expect_err("second open survey must conflict");
    assert!(duplicate
        .to_string()
        .contains("already has open requirement survey survey-1"));
    let listed = runtime
        .try_handle(request(
            "list-surveys",
            HostCommand::ListRequirementSurveys(ListRequirementSurveysCommand {
                owner_user_id: "user-1".to_string(),
                project_resource_id: Some("project-1".to_string()),
                source_task_id: None,
                status: Some(LocalRequirementSurveyStatus::Open),
                include_removed: false,
                limit: 20,
            }),
        ))
        .await
        .expect("list");
    assert!(matches!(
        listed,
        HostResult::RequirementSurveys { surveys } if surveys.len() == 1
    ));
    let removal = |owner_user_id: &str| {
        HostCommand::RemoveRequirementSurvey(RemoveRequirementSurveyCommand {
            owner_user_id: owner_user_id.into(),
            survey_id: "survey-1".into(),
        })
    };
    assert!(matches!(
        runtime
            .try_handle(request("remove-wrong-owner", removal("user-2")))
            .await,
        Err(LocalAgentRuntimeError::Storage(
            ClientStorageError::NotFound(_)
        ))
    ));
    for command_id in ["remove-survey", "remove-survey", "remove-survey-again"] {
        assert!(matches!(
            runtime.try_handle(request(command_id, removal("user-1"))).await.unwrap(),
            HostResult::RequirementSurveyRemoved { survey_id } if survey_id == "survey-1"
        ));
    }
    for include_removed in [false, true] {
        let result = runtime
            .try_handle(request(
                "list-after-removal",
                HostCommand::ListRequirementSurveys(ListRequirementSurveysCommand {
                    owner_user_id: "user-1".into(),
                    project_resource_id: Some("project-1".into()),
                    source_task_id: None,
                    status: Some(LocalRequirementSurveyStatus::Open),
                    include_removed,
                    limit: 1,
                }),
            ))
            .await
            .unwrap();
        assert!(matches!(
            result,
            HostResult::RequirementSurveys { surveys }
                if surveys.len() == usize::from(include_removed)
        ));
    }
    let opened = runtime
        .try_handle(request(
            "open-removed-survey",
            HostCommand::GetRequirementSurvey(GetRequirementSurveyCommand {
                owner_user_id: "user-1".into(),
                survey_id: "survey-1".into(),
            }),
        ))
        .await
        .unwrap();
    assert!(matches!(
        opened,
        HostResult::RequirementSurvey { survey }
            if survey.status == LocalRequirementSurveyStatus::Open && survey.version == 1
    ));
    let answers = BTreeMap::from([("deployment".to_string(), json!("local"))]);
    let resolved = runtime
        .try_handle(request(
            "resolve-survey",
            HostCommand::ResolveRequirementSurvey(ResolveRequirementSurveyCommand {
                owner_user_id: "user-1".to_string(),
                survey_id: "survey-1".to_string(),
                expected_version: 1,
                answers,
            }),
        ))
        .await
        .expect("resolve");
    let HostResult::RequirementSurveyResolved { resolution } = resolved else {
        panic!("expected resolved survey");
    };
    assert_eq!(
        resolution.survey.status,
        LocalRequirementSurveyStatus::Resolved
    );
    assert_eq!(resolution.survey.version, 2);
    assert_eq!(
        resolution.resumed_run.status,
        LocalAgentRunStatus::ContinuationReady
    );
    assert_eq!(
        resolution.resumed_run.continuation_input.as_ref().unwrap()["survey_id"],
        "survey-1"
    );
}

#[tokio::test]
async fn cancelling_a_run_removes_its_unanswerable_open_survey() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(20_000)));
    runtime
        .try_handle(request(
            "create-cancel-conversation",
            HostCommand::CreateConversation(CreateConversationCommand {
                conversation_id: "conversation-cancel".to_string(),
                owner_user_id: "user-1".to_string(),
                title: "Project".to_string(),
                resource: Some(LocalConversationResourceBinding {
                    kind: LocalConversationResourceKind::Project,
                    resource_id: "project-1".to_string(),
                }),
            }),
        ))
        .await
        .expect("conversation");
    runtime
        .try_handle(request(
            "create-cancel-run",
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-cancelled-survey".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "survey_test".to_string(),
                owner_entity_id: "survey-test-1".to_string(),
                profile_key: "task_execution".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({
                    "source_conversation_id": "conversation-cancel",
                    "prompt": "cancel"
                }),
                max_iterations: 8,
            }),
        ))
        .await
        .expect("create cancellable run");
    let claimed = runtime
        .try_handle(request(
            "claim-cancelled-run",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "worker-1".to_string(),
                lease_duration_ms: 30_000,
            }),
        ))
        .await
        .expect("claim cancellable run");
    let HostResult::Claim { claim: Some(claim) } = claimed else {
        panic!("expected cancellable run claim");
    };
    let waiting = runtime
        .try_handle(request(
            "wait-cancelled-run",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::WaitForUser {
                    prompt: json!({"survey_id": "survey-cancelled"}),
                    checkpoint: json!({"phase": "requirements"}),
                },
            }),
        ))
        .await
        .expect("wait cancellable run");
    let HostResult::Run {
        run: cancellable_run,
    } = waiting
    else {
        panic!("expected waiting cancellable Run");
    };
    runtime
        .try_handle(request(
            "create-cancelled-survey",
            HostCommand::CreateRequirementSurvey(CreateRequirementSurveyCommand {
                survey_id: "survey-cancelled".to_string(),
                owner_user_id: "user-1".to_string(),
                project_resource_id: "project-1".to_string(),
                source_conversation_id: "conversation-cancel".to_string(),
                source_run_id: "run-cancelled-survey".to_string(),
                source_task_id: None,
                title: "Cancelled requirements".to_string(),
                description: None,
                questions: vec![LocalRequirementSurveyQuestion {
                    question_id: "cancelled".to_string(),
                    prompt: "This survey will be discarded".to_string(),
                    response_kind: LocalRequirementSurveyResponseKind::Boolean,
                    required: true,
                    options: Vec::new(),
                }],
            }),
        ))
        .await
        .expect("create cancellable survey");
    runtime
        .try_handle(request(
            "cancel-survey-run",
            HostCommand::CancelRun(CancelRunCommand {
                owner_user_id: "user-1".to_string(),
                run_id: "run-cancelled-survey".to_string(),
                expected_version: Some(cancellable_run.version),
                reason: "user cancelled the task".to_string(),
            }),
        ))
        .await
        .expect("cancel survey run");
    let listed = runtime
        .try_handle(request(
            "list-after-cancel",
            HostCommand::ListRequirementSurveys(ListRequirementSurveysCommand {
                owner_user_id: "user-1".to_string(),
                project_resource_id: Some("project-1".to_string()),
                source_task_id: None,
                status: None,
                include_removed: false,
                limit: 20,
            }),
        ))
        .await
        .expect("list after cancel");
    assert!(matches!(
        listed,
        HostResult::RequirementSurveys { surveys } if surveys.is_empty()
    ));
}
