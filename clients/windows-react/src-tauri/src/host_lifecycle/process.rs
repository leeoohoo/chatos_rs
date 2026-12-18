use super::transport::ManagedHost;
use std::{collections::BTreeMap, path::Path, process::Stdio};
use tokio::process::Command;

const READ_ONLY_TOOL_NAMES: [&str; 33] = [
    "local_attachment_read",
    "project_git_snapshot",
    "project_git_diff",
    "read_file_raw",
    "read_file_range",
    "list_dir",
    "search_text",
    "read_file",
    "search_files",
    "todo_get_context",
    "todo_execution_options",
    "todo_dependency_options",
    "todo_list",
    "todo_read_progress",
    "team_asset_list",
    "team_asset_get",
    "team_asset_review_list",
    "project_dashboard_get",
    "capability_search",
    "capability_describe",
    "plugin_installer_search_npm",
    "plugin_installer_resolve_npm",
    "plugin_installer_inspect_npm",
    "plugin_installer_inspect_source",
    "agent_skill_activate",
    "agent_skill_read_resource",
    "agent_workspace_snapshot",
    "chat_list_members",
    "chat_read_all_unread",
    "chat_read_attachment",
    "process_poll",
    "process_log",
    "process_wait",
];
const APPROVAL_EXEMPT_TOOL_NAMES: [&str; 17] = [
    "open_edit_session",
    "stage_edit_batch",
    "abort_edit_session",
    "todo_progress_append",
    "todo_complete",
    "todo_block",
    "todo_add",
    "todo_update",
    "todo_reorder",
    "chat_document_create",
    "agent_propose_member",
    "agent_propose_existing_member",
    "agent_propose_member_removal",
    "chat_send_message",
    "chat_heartbeat_complete",
    "agent_cycle_complete",
    "plugin_installer_install_source",
];

pub(super) async fn spawn(
    executable: &Path,
    database: &Path,
    owner_user_id: String,
    credential_environment: &BTreeMap<String, String>,
    workers_enabled: bool,
    concurrency: HostConcurrencyConfiguration,
) -> Result<ManagedHost, String> {
    spawn_with_memory(
        executable,
        database,
        owner_user_id,
        credential_environment,
        workers_enabled,
        concurrency,
        None,
    )
    .await
}

pub(super) enum MemoryLaunchConfig<'a> {
    Remote {
        base_url: &'a str,
        source_id: &'a str,
        access_token: &'a str,
    },
    Device {
        source_id: &'a str,
        summary: Option<(&'a str, &'a str, Option<&'a str>)>,
    },
}

#[derive(Debug, Clone, Copy)]
pub(super) struct HostConcurrencyConfiguration {
    pub(super) maximum: usize,
    pub(super) initial: usize,
}

pub(super) async fn spawn_with_memory(
    executable: &Path,
    database: &Path,
    owner_user_id: String,
    credential_environment: &BTreeMap<String, String>,
    workers_enabled: bool,
    concurrency: HostConcurrencyConfiguration,
    memory: Option<MemoryLaunchConfig<'_>>,
) -> Result<ManagedHost, String> {
    let mut command = Command::new(executable);
    command
        .arg("--database")
        .arg(database)
        .arg("--owner-user-id")
        .arg(&owner_user_id);
    configure_tool_policy(&mut command);
    if !workers_enabled {
        command.arg("--disable-workers");
    }
    configure_concurrency(&mut command, concurrency);
    command
        .arg("--stdio")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    command.env_clear();
    configure_memory(&mut command, credential_environment, memory);
    let mut child = command.spawn().map_err(|error| error.to_string())?;
    let input = child
        .stdin
        .take()
        .ok_or_else(|| "Host stdin is unavailable".to_string())?;
    let output = child
        .stdout
        .take()
        .ok_or_else(|| "Host stdout is unavailable".to_string())?;
    Ok(ManagedHost::new(child, input, output, owner_user_id))
}

fn configure_memory(
    command: &mut Command,
    credentials: &BTreeMap<String, String>,
    memory: Option<MemoryLaunchConfig<'_>>,
) {
    let mut environment = safe_environment(credentials);
    environment.remove("CHATOS_MEMORY_ACCESS_TOKEN");
    match memory {
        Some(MemoryLaunchConfig::Remote {
            base_url,
            source_id,
            access_token,
        }) => {
            command
                .arg("--memory-base-url")
                .arg(base_url)
                .arg("--memory-source-id")
                .arg(source_id);
            environment.insert("CHATOS_MEMORY_ACCESS_TOKEN".into(), access_token.to_owned());
        }
        Some(MemoryLaunchConfig::Device { source_id, summary }) => {
            command
                .arg("--memory-local")
                .arg("--memory-source-id")
                .arg(source_id);
            if let Some((id, revision, level)) = summary {
                command.arg("--memory-summary-model").arg(id);
                environment.insert("CHATOS_DEVICE_SUMMARY_REVISION".into(), revision.into());
                if let Some(level) = level {
                    environment.insert("CHATOS_DEVICE_SUMMARY_THINKING".into(), level.into());
                }
            }
        }
        None => {}
    }
    command.envs(environment);
}

fn configure_tool_policy(command: &mut Command) {
    for tool_name in READ_ONLY_TOOL_NAMES {
        command.arg("--read-only-tool").arg(tool_name);
    }
    for tool_name in APPROVAL_EXEMPT_TOOL_NAMES {
        command.arg("--approval-exempt-tool").arg(tool_name);
    }
}

fn configure_concurrency(command: &mut Command, concurrency: HostConcurrencyConfiguration) {
    command
        .arg("--max-concurrent-work-items")
        .arg(concurrency.maximum.to_string())
        .arg("--initial-concurrent-work-items")
        .arg(concurrency.initial.to_string());
}

fn safe_environment(credential_environment: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    const ALLOWED: &[&str] = &[
        "APPDATA",
        "ComSpec",
        "HOME",
        "LANG",
        "LC_ALL",
        "LOCALAPPDATA",
        "PATH",
        "PATHEXT",
        "PROGRAMDATA",
        "ProgramFiles",
        "ProgramFiles(x86)",
        "SHELL",
        "SystemRoot",
        "TEMP",
        "TMP",
        "TMPDIR",
        "USER",
        "USERPROFILE",
        "WINDIR",
    ];
    let mut environment = ALLOWED
        .iter()
        .filter_map(|name| {
            std::env::var(name)
                .ok()
                .map(|value| ((*name).into(), value))
        })
        .collect::<BTreeMap<_, _>>();
    environment.extend(
        credential_environment
            .iter()
            .map(|(name, value)| (name.clone(), value.clone())),
    );
    environment
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host_lifecycle::{
        apply_scheduler_pressure,
        transport::{health_check, request, terminate},
    };
    use chatos_local_agent_protocol::{
        GetMessageTaskGraphCommand, HostCommand, HostResult, ListConversationsCommand,
        LocalAgentResourcePressureLevel,
    };

    fn test_concurrency() -> HostConcurrencyConfiguration {
        HostConcurrencyConfiguration {
            maximum: 2,
            initial: 2,
        }
    }

    #[test]
    fn host_launch_receives_distinct_maximum_and_initial_concurrency() {
        let mut command = Command::new("host-test");
        configure_concurrency(
            &mut command,
            HostConcurrencyConfiguration {
                maximum: 9,
                initial: 5,
            },
        );
        let arguments = command
            .as_std()
            .get_args()
            .map(|value| value.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        assert_eq!(
            arguments,
            vec![
                "--max-concurrent-work-items",
                "9",
                "--initial-concurrent-work-items",
                "5",
            ]
        );
    }

    #[tokio::test]
    #[ignore = "requires CHATOS_LOCAL_AGENT_HOST_TEST_PATH"]
    async fn prepared_sidecar_completes_real_health_handshake() {
        let executable = std::env::var_os("CHATOS_LOCAL_AGENT_HOST_TEST_PATH")
            .map(std::path::PathBuf::from)
            .expect("CHATOS_LOCAL_AGENT_HOST_TEST_PATH");
        let directory = tempfile::tempdir().expect("temporary database directory");
        let database = directory.path().join("agent.sqlite3");
        let mut host = spawn_with_memory(
            &executable,
            &database,
            "windows-integration-owner".to_string(),
            &BTreeMap::new(),
            true,
            test_concurrency(),
            Some(MemoryLaunchConfig::Remote {
                base_url: "http://127.0.0.1:1/api/memory",
                source_id: "chatos",
                access_token: "test-memory-token",
            }),
        )
        .await
        .expect("spawn prepared Host");

        health_check(&mut host)
            .await
            .expect("Host health handshake");
        apply_scheduler_pressure(&mut host, LocalAgentResourcePressureLevel::Serious)
            .await
            .expect("apply serious resource pressure");
        let health = request(&mut host, HostCommand::Health)
            .await
            .expect("pressure-aware health");
        let HostResult::Health {
            scheduler: Some(scheduler),
            ..
        } = health
        else {
            panic!("expected scheduler health snapshot")
        };
        assert_eq!(
            scheduler.pressure_level,
            LocalAgentResourcePressureLevel::Serious
        );
        assert_eq!(
            scheduler.effective_maximum_concurrent_work_items,
            scheduler.maximum_concurrent_work_items.div_ceil(2)
        );
        terminate(&mut host).await;

        assert!(host.child.try_wait().expect("child status").is_some());
    }

    #[tokio::test]
    #[ignore = "requires CHATOS_LOCAL_AGENT_HOST_TEST_PATH"]
    async fn prepared_sidecar_applies_distinct_initial_and_dynamic_targets() {
        let executable = std::env::var_os("CHATOS_LOCAL_AGENT_HOST_TEST_PATH")
            .map(std::path::PathBuf::from)
            .expect("CHATOS_LOCAL_AGENT_HOST_TEST_PATH");
        let directory = tempfile::tempdir().expect("temporary database directory");
        let database = directory.path().join("agent.sqlite3");
        let mut host = spawn_with_memory(
            &executable,
            &database,
            "windows-concurrency-owner".to_string(),
            &BTreeMap::new(),
            true,
            HostConcurrencyConfiguration {
                maximum: 9,
                initial: 5,
            },
            Some(MemoryLaunchConfig::Remote {
                base_url: "http://127.0.0.1:1/api/memory",
                source_id: "chatos",
                access_token: "test-memory-token",
            }),
        )
        .await
        .expect("spawn prepared Host");

        health_check(&mut host).await.expect("v53 health handshake");
        let initial = host.scheduler.clone().expect("initial scheduler snapshot");
        assert_eq!(initial.maximum_concurrent_work_items, 9);
        assert_eq!(initial.target_concurrent_work_items, 5);

        let updated = request(
            &mut host,
            HostCommand::SetSchedulerPressure(
                chatos_local_agent_protocol::SetSchedulerPressureCommand {
                    pressure_level: LocalAgentResourcePressureLevel::Normal,
                    target_concurrent_work_items: 7,
                },
            ),
        )
        .await
        .expect("dynamic target update");
        assert!(matches!(
            updated,
            HostResult::SchedulerPressureUpdated {
                pressure_level: LocalAgentResourcePressureLevel::Normal,
                target_concurrent_work_items: 7,
                effective_maximum_concurrent_work_items: 7,
            }
        ));
        health_check(&mut host)
            .await
            .expect("health after target update");
        let refreshed = host
            .scheduler
            .clone()
            .expect("refreshed scheduler snapshot");
        assert_eq!(refreshed.maximum_concurrent_work_items, 9);
        assert_eq!(refreshed.target_concurrent_work_items, 7);

        terminate(&mut host).await;
        assert!(host.child.try_wait().expect("child status").is_some());
    }

    #[tokio::test]
    #[ignore = "requires CHATOS_LOCAL_AGENT_HOST_TEST_PATH"]
    async fn prepared_sidecar_accepts_account_scoped_business_requests() {
        let executable = std::env::var_os("CHATOS_LOCAL_AGENT_HOST_TEST_PATH")
            .map(std::path::PathBuf::from)
            .expect("CHATOS_LOCAL_AGENT_HOST_TEST_PATH");
        let directory = tempfile::tempdir().expect("temporary database directory");
        let database = directory.path().join("agent.sqlite3");
        let owner = "windows-integration-owner";
        let mut host = spawn_with_memory(
            &executable,
            &database,
            owner.to_string(),
            &BTreeMap::new(),
            true,
            test_concurrency(),
            Some(MemoryLaunchConfig::Remote {
                base_url: "http://127.0.0.1:1/api/memory",
                source_id: "chatos",
                access_token: "test-memory-token",
            }),
        )
        .await
        .expect("spawn prepared Host");

        health_check(&mut host)
            .await
            .expect("Host health handshake");
        let result = request(
            &mut host,
            HostCommand::ListConversations(ListConversationsCommand {
                owner_user_id: owner.to_string(),
                before_updated_at_unix_ms: None,
                before_conversation_id: None,
                limit: 200,
            }),
        )
        .await
        .map_err(|error| error.message)
        .expect("list conversations");
        let HostResult::Conversations { page } = result else {
            panic!("expected conversations result")
        };
        assert!(page.conversations.is_empty());

        use chatos_local_agent_protocol::{
            CreateConversationCommand, GetConversationHistoryCommand,
            LocalConversationResourceBinding, LocalConversationResourceKind,
        };
        request(
            &mut host,
            HostCommand::CreateConversation(CreateConversationCommand {
                conversation_id: "offline".into(),
                owner_user_id: owner.into(),
                title: "Offline preview".into(),
                resource: Some(LocalConversationResourceBinding {
                    kind: LocalConversationResourceKind::Contact,
                    resource_id: "jiguli".into(),
                }),
            }),
        )
        .await
        .map_err(|error| error.message)
        .expect("create offline conversation");
        let history = |account: &str, local_turn_ids| {
            HostCommand::GetConversationHistory(GetConversationHistoryCommand {
                owner_user_id: account.into(),
                conversation_id: "offline".into(),
                before_cursor: None,
                limit: 10,
                local_turn_ids,
            })
        };
        let offline = request(&mut host, history(owner, None))
            .await
            .expect_err("Memory is offline");
        assert!(!offline.fatal);
        let local = request(&mut host, history(owner, Some(vec![])))
            .await
            .map_err(|error| error.message)
            .expect("preview without Memory");
        let HostResult::ConversationHistory { page } = local else {
            panic!("expected local preview")
        };
        assert_eq!(page.conversation.owner_user_id, owner);
        assert_eq!(page.pending_turn_ids, Some(vec![]));
        assert!(page.next_before_cursor.is_none());
        assert!(page.turns.is_empty());
        let foreign = request(&mut host, history("another-owner", Some(vec![])))
            .await
            .expect_err("preview requires the active owner");
        assert!(!foreign.fatal);

        let preview = request(
            &mut host,
            HostCommand::GetMessageTaskGraph(GetMessageTaskGraphCommand {
                summary_only: true,
                owner_user_id: owner.into(),
                source_conversation_id: "conversation".into(),
                source_turn_id: "turn".into(),
                source_user_message_id: Some("message".into()),
            }),
        )
        .await
        .map_err(|error| error.message)
        .expect("request graph preview");
        let HostResult::MessageTaskGraphSummary { summary } = preview else {
            panic!("expected a compact preview")
        };
        assert_eq!(summary.owner_user_id, owner);
        assert!(summary.preferred_task_id.is_none());
        assert_eq!(summary.refresh_policy.empty_retry_limit, 3);

        let rejected = request(
            &mut host,
            HostCommand::ListConversations(ListConversationsCommand {
                owner_user_id: "another-owner".to_string(),
                before_updated_at_unix_ms: None,
                before_conversation_id: None,
                limit: 200,
            }),
        )
        .await
        .expect_err("Host must reject a different account");
        assert!(!rejected.fatal);
        health_check(&mut host)
            .await
            .expect("an application rejection must not kill the transport");

        terminate(&mut host).await;
        assert!(host.child.try_wait().expect("child status").is_some());
    }

    #[test]
    fn device_launch_excludes_remote_token_and_pins_selected_revision() {
        let mut command = Command::new("unused");
        let credentials = BTreeMap::from([
            (
                "CHATOS_MEMORY_ACCESS_TOKEN".into(),
                "must-not-be-inherited".into(),
            ),
            ("CHATOS_LOCAL_AGENT_MODEL_A".into(), "synthetic".into()),
        ]);
        configure_memory(
            &mut command,
            &credentials,
            Some(MemoryLaunchConfig::Device {
                source_id: "chatos",
                summary: Some(("model", "revision", Some("low"))),
            }),
        );
        let launch = command.as_std();
        let args: Vec<_> = launch.get_args().map(|s| s.to_str().unwrap()).collect();
        assert_eq!(
            args,
            [
                "--memory-local",
                "--memory-source-id",
                "chatos",
                "--memory-summary-model",
                "model"
            ]
        );
        let env: BTreeMap<_, _> = launch
            .get_envs()
            .map(|(k, v)| (k.to_str().unwrap(), v.unwrap().to_str().unwrap()))
            .collect();
        assert!(!env.contains_key("CHATOS_MEMORY_ACCESS_TOKEN"));
        assert_eq!(env["CHATOS_DEVICE_SUMMARY_REVISION"], "revision");
        assert_eq!(env["CHATOS_LOCAL_AGENT_MODEL_A"], "synthetic");
    }

    #[test]
    fn child_environment_keeps_only_allowlisted_process_values_and_credentials() {
        let credentials = BTreeMap::from([(
            "CHATOS_LOCAL_AGENT_MODEL_TEST".to_string(),
            "secret".to_string(),
        )]);
        let environment = safe_environment(&credentials);
        assert_eq!(
            environment.get("CHATOS_LOCAL_AGENT_MODEL_TEST"),
            Some(&"secret".to_string())
        );
        assert!(!environment.contains_key("CHATOS_API_BASE_URL"));
    }

    #[test]
    fn host_policy_matches_the_macos_project_and_terminal_side_effect_boundary() {
        let mut command = Command::new("local-agent-host");
        configure_tool_policy(&mut command);
        let arguments = command
            .as_std()
            .get_args()
            .map(|value| value.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        for tool in READ_ONLY_TOOL_NAMES {
            let position = arguments
                .iter()
                .position(|argument| argument == tool)
                .unwrap();
            assert_eq!(arguments[position - 1], "--read-only-tool");
        }
        for tool in APPROVAL_EXEMPT_TOOL_NAMES {
            let position = arguments
                .iter()
                .position(|argument| argument == tool)
                .unwrap();
            assert_eq!(arguments[position - 1], "--approval-exempt-tool");
        }
        assert!(!arguments.iter().any(|argument| {
            matches!(
                argument.as_str(),
                "commit_edit_session"
                    | "execute_command"
                    | "process_write"
                    | "process_kill"
                    | "capability_invoke"
            )
        }));
        assert!(READ_ONLY_TOOL_NAMES.contains(&"capability_search"));
        assert!(READ_ONLY_TOOL_NAMES.contains(&"capability_describe"));
        assert!(READ_ONLY_TOOL_NAMES.contains(&"agent_skill_activate"));
        assert!(READ_ONLY_TOOL_NAMES.contains(&"agent_skill_read_resource"));
        assert!(READ_ONLY_TOOL_NAMES.contains(&"team_asset_list"));
        assert!(READ_ONLY_TOOL_NAMES.contains(&"team_asset_get"));
        assert!(READ_ONLY_TOOL_NAMES.contains(&"team_asset_review_list"));
        assert!(READ_ONLY_TOOL_NAMES.contains(&"project_dashboard_get"));
        assert!(!READ_ONLY_TOOL_NAMES.contains(&"project_dashboard_update"));
        assert!(!APPROVAL_EXEMPT_TOOL_NAMES.contains(&"team_asset_create"));
        assert!(!APPROVAL_EXEMPT_TOOL_NAMES.contains(&"team_asset_update"));
        assert!(!APPROVAL_EXEMPT_TOOL_NAMES.contains(&"team_asset_review_resolve"));
        assert!(!READ_ONLY_TOOL_NAMES.contains(&"capability_invoke"));
        assert!(!APPROVAL_EXEMPT_TOOL_NAMES.contains(&"capability_invoke"));
    }
}
