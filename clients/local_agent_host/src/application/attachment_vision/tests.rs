use super::*;
use crate::{LocalMemoryRuntimeConfig, LocalToolExecutor};
use async_trait::async_trait;
use chatos_agent_profiles::TransientLocalModelRuntime;
use chatos_ai_runtime::{AiRuntime, ContextualTurnRunner, ModelRuntimeConfig};
use chatos_client_storage::PostgresClientStorage;
use chatos_local_agent_ports::LocalMemoryOutboxStore;
use chatos_local_agent_protocol::{
    ClaimNextRunCommand, ClaimNextToolCommand, CommitStepCommand, CommitToolCommand,
    CreateConversationCommand, CreateRunCommand, HostCommand, HostRequestEnvelope, HostResult,
    LocalAgentRunClaim, LocalAgentStepOutcome, LocalAgentToolCall, LocalAgentToolOutcome,
    LocalConversationAttachmentSpec, LocalConversationResourceBinding,
    LocalConversationResourceKind, ResolveToolAttachmentCommand, StartConversationTurnCommand,
    LOCAL_AGENT_PROTOCOL_VERSION, SEARCH_PROJECT_HISTORY_TOOL_NAME,
};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;

const OWNER: &str = "image-owner";
const REFERENCE: &str = "local-attachment:screenshot";
const USER_MESSAGE: &str = "Review the navigation design.";
const TASK_PROMPT: &str = "Check the complete messaging workflow.";
const READ_PROMPT: &str =
    "The messages entry moved in the previous step. Which item does the arrow point to now?";
const DESCRIPTION: &str = "The arrow points to the messages entry.";
const IMAGE: &str = "data:image/png;base64,AA==";

struct SelectedModel(String);

#[async_trait]
impl LocalModelRuntimeResolver for SelectedModel {
    async fn resolve_model_runtime(
        &self,
        owner: &str,
        reference: &str,
        revision: &str,
    ) -> Result<TransientLocalModelRuntime, String> {
        assert_eq!((owner, reference, revision), (OWNER, "selected", "frozen"));
        let mut model_config =
            ModelRuntimeConfig::openai_compatible(&self.0, "fake-key", "selected-model", "gpt");
        model_config.supports_images = Some(true);
        model_config.instructions = Some("Other profile instructions".into());
        model_config.responses_compaction_threshold = Some(100_000);
        Ok(TransientLocalModelRuntime {
            runner: Arc::new(ContextualTurnRunner::new(AiRuntime::default(), None)),
            model_config,
        })
    }
}

async fn send(runtime: &LocalAgentRuntime, command: HostCommand) -> HostResult {
    runtime
        .try_handle(HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: uuid::Uuid::new_v4().to_string(),
            command,
        })
        .await
        .unwrap()
}

async fn claim_run(runtime: &LocalAgentRuntime) -> LocalAgentRunClaim {
    let HostResult::Claim { claim: Some(claim) } = send(
        runtime,
        HostCommand::ClaimNextRun(ClaimNextRunCommand {
            owner_user_id: OWNER.into(),
            worker_id: "model-worker".into(),
            lease_duration_ms: 30_000,
        }),
    )
    .await
    else {
        panic!("expected a Run claim")
    };
    claim
}

async fn commit_step(
    runtime: &LocalAgentRuntime,
    claim: LocalAgentRunClaim,
    outcome: LocalAgentStepOutcome,
) {
    send(
        runtime,
        HostCommand::CommitStep(CommitStepCommand {
            owner_user_id: OWNER.into(),
            run_id: claim.run.run_id,
            claim_token: claim.claim_token,
            expected_version: claim.run.version,
            outcome,
        }),
    )
    .await;
}

async fn receive_vision_request(listener: TcpListener) -> Value {
    let (socket, _) = listener.accept().await.unwrap();
    let mut input = BufReader::new(socket);
    let mut line = String::new();
    input.read_line(&mut line).await.unwrap();
    assert_eq!(line.trim_end(), "POST /responses HTTP/1.1");
    let mut length = None;
    loop {
        line.clear();
        assert_ne!(input.read_line(&mut line).await.unwrap(), 0);
        if line == "\r\n" {
            break;
        }
        if let Some((key, value)) = line.split_once(':') {
            if key.eq_ignore_ascii_case("content-length") {
                length = Some(value.trim().parse::<usize>().unwrap());
            }
        }
    }
    let mut bytes = vec![0; length.unwrap()];
    input.read_exact(&mut bytes).await.unwrap();
    let body =
        json!({"id":"image-response-1","status":"completed","output_text":DESCRIPTION,"output":[]})
            .to_string();
    input.get_mut().write_all(
        format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).as_bytes()
    ).await.unwrap();
    serde_json::from_slice(&bytes).unwrap()
}

#[tokio::test]
async fn image_tools_use_the_frozen_model_without_conversation_history() {
    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Lookup {
        Reference,
        AttachedId,
        SearchedId,
        UnsearchedId,
        ForeignProjectId,
    }

    for (task, lookup) in [
        (false, Lookup::Reference),
        (true, Lookup::Reference),
        (false, Lookup::AttachedId),
        (true, Lookup::AttachedId),
        (true, Lookup::SearchedId),
        (true, Lookup::UnsearchedId),
        (true, Lookup::ForeignProjectId),
    ] {
        let store = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
        store
            .configure_memory_projection(OWNER, "test-source", 0)
            .await
            .unwrap();
        let runtime = Arc::new(LocalAgentRuntime::new(store.clone()));
        let project_id = match lookup {
            Lookup::Reference => None,
            Lookup::ForeignProjectId => Some("other-project"),
            _ => Some("project-1"),
        };
        let attachment = LocalConversationAttachmentSpec {
            attachment_id: "image-1".into(),
            display_name: "screenshot.png".into(),
            media_type: "image/png".into(),
            byte_size: 1,
            sha256: "a".repeat(64),
            authorized_local_ref: REFERENCE.into(),
            metadata: json!({}),
        };
        send(
            &runtime,
            HostCommand::StartConversationTurn(StartConversationTurnCommand {
                owner_user_id: OWNER.into(),
                conversation_id: "conversation-1".into(),
                expected_conversation_version: 1,
                conversation_if_missing: Some(CreateConversationCommand {
                    conversation_id: "conversation-1".into(),
                    owner_user_id: OWNER.into(),
                    title: "Image test".into(),
                    resource: Some(LocalConversationResourceBinding {
                        kind: if project_id.is_some() { LocalConversationResourceKind::Project } else { LocalConversationResourceKind::Contact },
                        resource_id: if project_id.is_some() { "project-1" } else { "test-agent" }.into(),
                    }),
                }),
                turn_id: "turn-1".into(),
                message_id: "message-1".into(),
                run_id: "main-run".into(),
                message: USER_MESSAGE.into(),
                message_metadata: json!({"agent_id":if project_id.is_some() { "jiguli" } else { "test-agent" },"agent_name":"Test agent"}),
                attachments: vec![attachment.clone()],
                model_config_ref: "selected".into(),
                model_config_revision: "frozen".into(),
                capability_policy_revision: "policy-1".into(),
                max_iterations: 8,
            }),
        )
        .await;
        if task {
            let parent = claim_run(&runtime).await;
            commit_step(
                &runtime,
                parent,
                LocalAgentStepOutcome::Succeed {
                    output: json!({"content":"Parent reply"}),
                },
            )
            .await;
            send(
                &runtime,
                HostCommand::CreateRun(CreateRunCommand {
                    run_id: "task-run".into(),
                    owner_user_id: OWNER.into(),
                    owner_entity_type: "task".into(),
                    owner_entity_id: "task-1".into(),
                    profile_key: "task_execution".into(),
                    model_config_ref: "selected".into(),
                    model_config_revision: "frozen".into(),
                    capability_policy_revision: "policy-1".into(),
                    input: json!({
                        "source_conversation_id":"conversation-1",
                        "source_user_message":USER_MESSAGE,
                        "project_id": project_id,
                        "attachments": if lookup == Lookup::AttachedId { vec![attachment] } else { vec![] },
                        "agent_id": "jiguli",
                        "prompt":TASK_PROMPT
                    }),
                    max_iterations: 8,
                }),
            )
            .await;
        }
        if matches!(lookup, Lookup::SearchedId | Lookup::ForeignProjectId) {
            let run = claim_run(&runtime).await;
            commit_step(
                &runtime,
                run,
                LocalAgentStepOutcome::WaitForTool {
                    batch_id: "search-history-batch".into(),
                    tool_calls: vec![LocalAgentToolCall {
                        call_id: "search-history-call".into(),
                        tool_name: SEARCH_PROJECT_HISTORY_TOOL_NAME.into(),
                        arguments: json!({
                            "query":"只在旧任务里出现的截图",
                            "message_id":"",
                            "cursor":"",
                            "offset":0
                        }),
                        side_effecting: false,
                        requires_approval: false,
                    }],
                    checkpoint: json!({"response":{"request_input_items":[]}}),
                },
            )
            .await;
            let HostResult::ToolClaim {
                claim: Some(search),
            } = send(
                &runtime,
                HostCommand::ClaimNextTool(ClaimNextToolCommand {
                    owner_user_id: OWNER.into(),
                    worker_id: "shared-worker".into(),
                    lease_duration_ms: 30_000,
                    include_tool_names: Some(vec![SEARCH_PROJECT_HISTORY_TOOL_NAME.into()]),
                    exclude_tool_names: Vec::new(),
                    execution_route: Some(LocalAgentToolExecutionRoute::Shared),
                }),
            )
            .await
            else {
                panic!("expected a search claim")
            };
            let outcome = if lookup == Lookup::SearchedId {
                let legacy_record = json!({
                    "conversation_id":"older-task", "conversation_turn_id":"older-run", "message_id":"older-worker-message",
                    "role":"user", "message_source":"conversation_continuation", "content":"只在旧任务里出现的截图标出了消息入口。",
                    "metadata": {"tenant_id":OWNER,"memory_project_id":"project-1","thread_kind":"agent_task",
                        "source_conversation_id":"conversation-1", "owner_entity_type":"task","owner_entity_id":"older-task",
                        "ui_attachments":[{"attachment_id":"image-1","display_name":"screenshot.png","media_type":"image/png"}]
                    }
                });
                store
                    .enqueue_memory_record(
                        "older-worker-message",
                        OWNER,
                        "test-source",
                        "older-task",
                        &legacy_record,
                        1,
                    )
                    .await
                    .unwrap();
                let memory = LocalMemoryRuntimeConfig::new(
                    "http://127.0.0.1:1/api/memory",
                    "test-source",
                    Duration::from_millis(250),
                )
                .with_access_token(Some("test-token".into()))
                .build_services(store.clone(), OWNER)
                .unwrap();
                let tool = super::super::project_history::LocalProjectHistoryTool {
                    runtime: runtime.clone(),
                    owner_user_id: OWNER.into(),
                    memory: Some(memory.project_history),
                };
                let outcome = tool.execute_tool(&search.invocation).await.unwrap();
                let LocalAgentToolOutcome::Succeeded { output } = &outcome else {
                    panic!("search did not succeed: {outcome:?}")
                };
                assert_eq!(output["messages"].as_array().unwrap().len(), 1);
                assert_eq!(output["messages"][0]["message_id"], "older-worker-message");
                assert_eq!(output["messages"][0]["task_id"], "older-task");
                assert_eq!(
                    output["messages"][0]["attachments"][0]["attachment_id"],
                    "image-1"
                );
                outcome
            } else {
                // Even a stale search result cannot authorize a different project's attachment.
                LocalAgentToolOutcome::Succeeded {
                    output: json!({"messages":[{"attachments":[{"attachment_id":"image-1"}]}]}),
                }
            };
            send(
                &runtime,
                HostCommand::CommitTool(CommitToolCommand {
                    owner_user_id: OWNER.into(),
                    invocation_id: search.invocation.invocation_id,
                    claim_token: search.claim_token,
                    expected_version: search.invocation.version,
                    outcome,
                }),
            )
            .await;
        }
        let run = claim_run(&runtime).await;
        commit_step(&runtime, run, LocalAgentStepOutcome::WaitForTool {
            batch_id: "read-batch".into(),
            tool_calls: vec![LocalAgentToolCall {
                call_id: "read-call".into(),
                tool_name: READ_IMAGE_TOOL_NAME.into(),
                arguments: if lookup != Lookup::Reference { json!({"attachment_id":"image-1","prompt":READ_PROMPT}) }
                    else { json!({"authorized_local_ref":REFERENCE,"prompt":READ_PROMPT}) },
                side_effecting: false,
                requires_approval: false,
            }],
            checkpoint: json!({"response":{"request_input_items":[{"role":"user","content":"Older conversation"}]}}),
        }).await;
        let HostResult::ToolClaim { claim: Some(claim) } = send(
            &runtime,
            HostCommand::ClaimNextTool(ClaimNextToolCommand {
                owner_user_id: OWNER.into(),
                worker_id: "platform-worker".into(),
                lease_duration_ms: 30_000,
                include_tool_names: Some(vec![READ_IMAGE_TOOL_NAME.into()]),
                exclude_tool_names: Vec::new(),
                execution_route: Some(LocalAgentToolExecutionRoute::Platform),
            }),
        )
        .await
        else {
            panic!("expected a read_image call")
        };
        let unauthorized = matches!(lookup, Lookup::UnsearchedId | Lookup::ForeignProjectId);
        if lookup != Lookup::Reference {
            let response = runtime
                .try_handle(HostRequestEnvelope {
                    protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
                    command_id: uuid::Uuid::new_v4().to_string(),
                    command: HostCommand::ResolveToolAttachment(ResolveToolAttachmentCommand {
                        owner_user_id: OWNER.into(),
                        invocation_id: claim.invocation.invocation_id.clone(),
                        claim_token: claim.claim_token.clone(),
                        expected_version: claim.invocation.version,
                    }),
                })
                .await;
            if unauthorized {
                assert!(response.is_err());
            } else {
                let HostResult::ConversationAttachment {
                    attachment: Some(attachment),
                } = response.unwrap()
                else {
                    panic!("expected the source attachment");
                };
                assert_eq!(attachment.conversation_id, "conversation-1");
                assert_eq!(attachment.authorized_local_ref, REFERENCE);
            }
        }
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let vision = AttachmentVision::new(
            Arc::clone(&runtime),
            Arc::new(SelectedModel(format!(
                "http://{}",
                listener.local_addr().unwrap()
            ))),
        );
        let mut command = InterpretAttachmentImageCommand {
            owner_user_id: OWNER.into(),
            invocation_id: claim.invocation.invocation_id,
            claim_token: "wrong-token".into(),
            expected_version: claim.invocation.version,
            image_url: IMAGE.into(),
        };
        assert!(vision.interpret(&command).await.is_err());
        command.claim_token = claim.claim_token;
        if unauthorized {
            let error = vision.interpret(&command).await.unwrap_err();
            assert!(error.contains("not authorized for this Run"), "{error}");
            continue;
        }
        let mock = tokio::spawn(receive_vision_request(listener));
        let description = vision.interpret(&command).await.unwrap();
        let payload = mock.await.unwrap();
        assert_eq!(payload["model"], "selected-model");
        assert_eq!(payload["instructions"], READ_IMAGE_INSTRUCTIONS);
        assert_eq!(payload["input"].as_array().unwrap().len(), 1);
        assert_eq!(payload["input"][0]["content"][1]["image_url"], IMAGE);
        let prompt = payload["input"][0]["content"][0]["text"].as_str().unwrap();
        assert_eq!(prompt, READ_PROMPT);
        assert!(!payload.to_string().contains(USER_MESSAGE));
        assert!(!payload.to_string().contains(TASK_PROMPT));
        assert!(!payload.to_string().contains("Older conversation"));
        assert!(payload.get("tools").is_none() && payload.get("context_management").is_none());
        let HostResult::ToolCommit { result } = send(
            &runtime,
            HostCommand::CommitTool(CommitToolCommand {
                owner_user_id: OWNER.into(),
                invocation_id: command.invocation_id,
                claim_token: command.claim_token,
                expected_version: command.expected_version,
                outcome: LocalAgentToolOutcome::Succeeded {
                    output: json!({"text":description}),
                },
            }),
        )
        .await
        else {
            panic!("expected a text tool result")
        };
        let continuation = result.run.continuation_input.unwrap();
        assert_eq!(
            continuation["invocations"][0]["result"],
            json!({"text": DESCRIPTION})
        );
        assert!(!continuation.to_string().contains("base64"));
    }
}
