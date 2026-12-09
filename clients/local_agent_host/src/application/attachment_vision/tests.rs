use super::*;
use async_trait::async_trait;
use chatos_agent_profiles::TransientLocalModelRuntime;
use chatos_ai_runtime::{AiRuntime, ContextualTurnRunner, ModelRuntimeConfig};
use chatos_client_storage::SqliteClientStorage;
use chatos_local_agent_protocol::{
    ClaimNextRunCommand, ClaimNextToolCommand, CommitStepCommand, CommitToolCommand,
    CreateConversationCommand, CreateRunCommand, HostCommand, HostRequestEnvelope, HostResult,
    LocalAgentRunClaim, LocalAgentStepOutcome, LocalAgentToolCall, LocalAgentToolOutcome,
    LocalConversationAttachmentSpec, LocalConversationResourceBinding,
    LocalConversationResourceKind, StartConversationTurnCommand, LOCAL_AGENT_PROTOCOL_VERSION,
};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;

const OWNER: &str = "image-owner";
const REFERENCE: &str = "local-attachment:screenshot";
const USER_MESSAGE: &str = "Review the navigation design.";
const TASK_PROMPT: &str = "Check the complete messaging workflow.";
const READ_PROMPT: &str = "The messages entry moved in the previous step. Which item does the arrow point to now?";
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
    for task in [false, true] {
        let store = Arc::new(SqliteClientStorage::connect_memory().await.unwrap());
        let runtime = Arc::new(LocalAgentRuntime::new(store));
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
                        kind: LocalConversationResourceKind::Contact,
                        resource_id: "test-agent".into(),
                    }),
                }),
                turn_id: "turn-1".into(),
                message_id: "message-1".into(),
                run_id: "main-run".into(),
                message: USER_MESSAGE.into(),
                message_metadata: json!({"agent_id":"test-agent","agent_name":"Test agent"}),
                attachments: vec![LocalConversationAttachmentSpec {
                    attachment_id: "image-1".into(),
                    display_name: "screenshot.png".into(),
                    media_type: "image/png".into(),
                    byte_size: 1,
                    sha256: "a".repeat(64),
                    authorized_local_ref: REFERENCE.into(),
                    metadata: json!({}),
                }],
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
            send(&runtime, HostCommand::CreateRun(CreateRunCommand {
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
                    "prompt":TASK_PROMPT
                }),
                max_iterations: 8,
            })).await;
        }
        let run = claim_run(&runtime).await;
        commit_step(&runtime, run, LocalAgentStepOutcome::WaitForTool {
            batch_id: "read-batch".into(),
            tool_calls: vec![LocalAgentToolCall {
                call_id: "read-call".into(),
                tool_name: READ_IMAGE_TOOL_NAME.into(),
                arguments: json!({"authorized_local_ref":REFERENCE,"prompt":READ_PROMPT}),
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
