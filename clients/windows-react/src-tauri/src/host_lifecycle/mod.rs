mod diagnostics;
mod process;
pub(crate) mod transport;

use crate::{
    agent_conversation::{
        team_todo::recover_agent_team_run_control_journal, AgentConversationStore,
    },
    app_data_transaction::ensure_owned_directory,
    attachment_tool_worker::AttachmentToolWorker,
    authentication::{runtime_api_base_url, AuthenticationManager},
    connector_state, control_plane,
    local_terminal::LocalTerminalRegistry,
    machine_resource_governor::MachineResourceGovernor,
    plugin_application::PluginApplicationManager,
    terminal_tool_worker::TerminalToolWorker,
    tool_approval::session::ApprovalSessionAllowlist,
};
use chatos_local_agent_protocol::{
    HostCommand, HostResult, LocalAgentHostSchedulerSnapshot, LocalAgentResourcePressureLevel,
    SetSchedulerPressureCommand, LOCAL_AGENT_PROTOCOL_VERSION,
};
use diagnostics::{
    classify_authentication_error, classify_error, HostDiagnostics, HostDiagnosticsSnapshot,
};
use process::{spawn, spawn_with_memory, HostConcurrencyConfiguration, MemoryLaunchConfig};
use serde::Serialize;
use std::{collections::BTreeMap, path::PathBuf};
use tauri::{AppHandle, Manager, State};
use tokio::sync::Mutex;
use transport::{health_check, request, terminate, ManagedHost};

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostLifecycleSnapshot {
    phase: &'static str,
    ready: bool,
    protocol_version: u32,
    detail: String,
    retryable: bool,
}

impl HostLifecycleSnapshot {
    fn stopped(detail: impl Into<String>, retryable: bool) -> Self {
        Self {
            phase: "stopped",
            ready: false,
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            detail: detail.into(),
            retryable,
        }
    }

    fn ready() -> Self {
        Self {
            phase: "ready",
            ready: true,
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            detail: "Local Agent Host 已完成协议握手。".to_string(),
            retryable: false,
        }
    }
}

pub struct HostManager {
    device_refresh: Mutex<()>,
    process: Mutex<Option<ManagedHost>>,
    model_catalog: Mutex<Option<(String, Vec<control_plane::ControlPlaneModelOption>)>>,
    scheduler_pressure: Mutex<LocalAgentResourcePressureLevel>,
    diagnostics: HostDiagnostics,
    approval_sessions: ApprovalSessionAllowlist,
}

impl Default for HostManager {
    fn default() -> Self {
        Self {
            device_refresh: Mutex::new(()),
            process: Mutex::new(None),
            model_catalog: Mutex::new(None),
            scheduler_pressure: Mutex::new(LocalAgentResourcePressureLevel::Normal),
            diagnostics: HostDiagnostics::default(),
            approval_sessions: ApprovalSessionAllowlist::default(),
        }
    }
}

#[derive(Debug)]
pub(crate) struct HostExecutionError {
    pub(crate) code: Option<String>,
    pub(crate) message: String,
}

impl HostManager {
    async fn terminate_process(&self) {
        self.approval_sessions.reset();
        let mut process = self.process.lock().await;
        if let Some(host) = process.as_mut() {
            terminate(host).await;
        }
        *process = None;
        *self.model_catalog.lock().await = None;
    }

    pub async fn shutdown(&self) {
        self.diagnostics.record("host_shutdown", "requested").await;
        self.terminate_process().await;
        self.diagnostics.record("host_shutdown", "stopped").await;
    }

    async fn current_scheduler_pressure(&self) -> LocalAgentResourcePressureLevel {
        *self.scheduler_pressure.lock().await
    }

    pub(crate) async fn update_scheduler_pressure(
        &self,
        pressure_level: LocalAgentResourcePressureLevel,
    ) -> Result<(), String> {
        *self.scheduler_pressure.lock().await = pressure_level;
        self.apply_scheduler_update(pressure_level, None)
            .await
            .map(|_| ())
    }

    pub(crate) async fn update_scheduler_target(&self, target: usize) -> Result<bool, String> {
        let pressure = self.current_scheduler_pressure().await;
        self.apply_scheduler_update(pressure, Some(target)).await
    }

    async fn apply_scheduler_update(
        &self,
        pressure_level: LocalAgentResourcePressureLevel,
        requested_target: Option<usize>,
    ) -> Result<bool, String> {
        let mut process = self.process.lock().await;
        let Some(host) = process.as_mut() else {
            return Ok(false);
        };
        let Some(current) = host.scheduler.clone() else {
            terminate(host).await;
            *process = None;
            drop(process);
            *self.model_catalog.lock().await = None;
            self.approval_sessions.reset();
            return Err("Local Agent Host scheduler snapshot is unavailable.".to_string());
        };
        let target = requested_target.unwrap_or(current.target_concurrent_work_items);
        if !(1..=current.maximum_concurrent_work_items).contains(&target) {
            return Ok(false);
        }
        let response = request(
            host,
            HostCommand::SetSchedulerPressure(SetSchedulerPressureCommand {
                pressure_level,
                target_concurrent_work_items: target,
            }),
        )
        .await;
        let valid = match response {
            Ok(HostResult::SchedulerPressureUpdated {
                pressure_level: applied,
                target_concurrent_work_items: applied_target,
                effective_maximum_concurrent_work_items,
            }) if applied == pressure_level
                && applied_target == target
                && (1..=current.maximum_concurrent_work_items)
                    .contains(&effective_maximum_concurrent_work_items)
                && effective_maximum_concurrent_work_items <= applied_target =>
            {
                if let Some(scheduler) = host.scheduler.as_mut() {
                    scheduler.pressure_level = applied;
                    scheduler.target_concurrent_work_items = applied_target;
                    scheduler.effective_maximum_concurrent_work_items =
                        effective_maximum_concurrent_work_items;
                }
                return Ok(true);
            }
            Ok(_) => "Local Agent Host scheduler pressure response is invalid.".to_string(),
            Err(error) => error.message,
        };
        terminate(host).await;
        *process = None;
        drop(process);
        *self.model_catalog.lock().await = None;
        self.approval_sessions.reset();
        self.diagnostics
            .record("host_scheduler_update", classify_error(&valid))
            .await;
        Err(valid)
    }

    pub(crate) async fn execute(&self, command: HostCommand) -> Result<HostResult, String> {
        self.execute_detailed(command)
            .await
            .map_err(|error| error.message)
    }

    pub(crate) async fn execute_detailed(
        &self,
        command: HostCommand,
    ) -> Result<HostResult, HostExecutionError> {
        let mut process = self.process.lock().await;
        let Some(host) = process.as_mut() else {
            return Err(HostExecutionError {
                code: Some("host_unavailable".into()),
                message: "Local Agent Host 尚未就绪。".into(),
            });
        };
        if command
            .owner_user_id()
            .is_some_and(|owner| owner != host.owner_user_id)
        {
            return Err(HostExecutionError {
                code: Some("owner_mismatch".into()),
                message: "Local Agent Host 当前账号与请求账号不一致。".into(),
            });
        }
        match request(host, command).await {
            Ok(result) => Ok(result),
            Err(error) => {
                if error.fatal {
                    terminate(host).await;
                    *process = None;
                    *self.model_catalog.lock().await = None;
                    self.approval_sessions.reset();
                }
                self.diagnostics
                    .record("host_request", classify_error(&error.message))
                    .await;
                Err(HostExecutionError {
                    code: error.code,
                    message: error.message,
                })
            }
        }
    }

    pub(crate) async fn model_options(
        &self,
        owner_user_id: &str,
    ) -> Result<Vec<control_plane::ControlPlaneModelOption>, String> {
        let catalog = self.model_catalog.lock().await;
        let Some((owner, options)) = catalog.as_ref() else {
            return Err("模型目录尚未就绪。".into());
        };
        if owner != owner_user_id {
            return Err("模型目录与当前账号不一致。".into());
        }
        Ok(options.clone())
    }

    pub(crate) fn approval_sessions(&self) -> &ApprovalSessionAllowlist {
        &self.approval_sessions
    }

    pub(crate) fn reset_approval_sessions(&self) {
        self.approval_sessions.reset();
    }

    pub(crate) async fn is_running_for(&self, owner_user_id: &str) -> bool {
        let mut process = self.process.lock().await;
        let running = process.as_mut().is_some_and(|host| {
            host.owner_user_id == owner_user_id
                && host
                    .child
                    .try_wait()
                    .ok()
                    .is_some_and(|status| status.is_none())
        });
        if !running {
            *process = None;
            *self.model_catalog.lock().await = None;
            self.approval_sessions.reset();
        }
        running
    }

    pub(crate) async fn scheduler_snapshot(&self) -> Option<LocalAgentHostSchedulerSnapshot> {
        let mut process = self.process.lock().await;
        let host = process.as_mut()?;
        if let Err(error) = health_check(host).await {
            terminate(host).await;
            *process = None;
            drop(process);
            *self.model_catalog.lock().await = None;
            self.approval_sessions.reset();
            self.diagnostics
                .record("host_scheduler_snapshot", classify_error(&error))
                .await;
            return None;
        }
        host.scheduler.clone()
    }
}

#[tauri::command]
pub async fn host_diagnostics(
    manager: State<'_, HostManager>,
) -> Result<HostDiagnosticsSnapshot, String> {
    Ok(manager.diagnostics.snapshot().await)
}

#[tauri::command]
pub async fn host_lifecycle_snapshot(
    manager: State<'_, HostManager>,
    attachment_worker: State<'_, AttachmentToolWorker>,
    terminal_worker: State<'_, TerminalToolWorker>,
    local_terminals: State<'_, LocalTerminalRegistry>,
    plugin_applications: State<'_, PluginApplicationManager>,
) -> Result<HostLifecycleSnapshot, String> {
    let mut process = manager.process.lock().await;
    let Some(host) = process.as_mut() else {
        plugin_applications.reset().await;
        local_terminals.reset().await;
        return Ok(HostLifecycleSnapshot::stopped(
            "登录账号确定后才能启动本地服务。",
            false,
        ));
    };
    if host
        .child
        .try_wait()
        .map_err(|error| error.to_string())?
        .is_some()
    {
        *process = None;
        *manager.model_catalog.lock().await = None;
        manager.approval_sessions.reset();
        attachment_worker.reset().await;
        terminal_worker.reset().await;
        plugin_applications.reset().await;
        local_terminals.reset().await;
        manager
            .diagnostics
            .record("host_process_exit", "unexpected")
            .await;
        return Ok(HostLifecycleSnapshot::stopped(
            "Local Agent Host 已退出，可以重新启动。",
            true,
        ));
    }
    match health_check(host).await {
        Ok(()) => Ok(HostLifecycleSnapshot::ready()),
        Err(error) => {
            terminate(host).await;
            *process = None;
            *manager.model_catalog.lock().await = None;
            manager.approval_sessions.reset();
            attachment_worker.reset().await;
            terminal_worker.reset().await;
            plugin_applications.reset().await;
            local_terminals.reset().await;
            manager
                .diagnostics
                .record("host_health_check", classify_error(&error))
                .await;
            Ok(HostLifecycleSnapshot {
                phase: "degraded",
                ready: false,
                protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
                detail: error,
                retryable: true,
            })
        }
    }
}

#[tauri::command]
pub async fn start_local_agent_host(
    app: AppHandle,
    manager: State<'_, HostManager>,
    conversations: State<'_, AgentConversationStore>,
    attachment_worker: State<'_, AttachmentToolWorker>,
    terminal_worker: State<'_, TerminalToolWorker>,
    local_terminals: State<'_, LocalTerminalRegistry>,
    plugin_applications: State<'_, PluginApplicationManager>,
    authentication: State<'_, AuthenticationManager>,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
) -> Result<HostLifecycleSnapshot, String> {
    if let Err(error) = validate_owner(&owner_user_id) {
        manager
            .diagnostics
            .record("host_start", "invalid_owner")
            .await;
        return Err(error);
    }
    let access_token = match authentication.access_token_for_owner(&owner_user_id).await {
        Ok(token) => token,
        Err(error) => {
            manager
                .diagnostics
                .record("host_authentication", classify_authentication_error(&error))
                .await;
            return Err(error);
        }
    };
    manager.diagnostics.record("host_start", "requested").await;
    let mut process = manager.process.lock().await;
    if let Some(host) = process.as_mut() {
        let catalog_ready = manager
            .model_catalog
            .lock()
            .await
            .as_ref()
            .is_some_and(|(owner, options)| owner == &owner_user_id && !options.is_empty());
        if host.owner_user_id == owner_user_id && catalog_ready && health_check(host).await.is_ok()
        {
            let pressure = manager.current_scheduler_pressure().await;
            if apply_scheduler_pressure(host, pressure).await.is_ok() {
                attachment_worker
                    .configure(app.clone(), owner_user_id.clone())
                    .await;
                terminal_worker
                    .configure(app.clone(), owner_user_id.clone())
                    .await;
                manager
                    .diagnostics
                    .record("host_start", "already_ready")
                    .await;
                return Ok(HostLifecycleSnapshot::ready());
            }
        }
        terminate(host).await;
        *process = None;
        manager
            .diagnostics
            .record("host_replace", "previous_stopped")
            .await;
    }
    plugin_applications.reset().await;
    local_terminals.reset().await;
    manager.approval_sessions.reset();
    *manager.model_catalog.lock().await = None;

    let executable = match host_executable(&app) {
        Ok(executable) => executable,
        Err(error) => {
            manager
                .diagnostics
                .record("host_executable", "unavailable")
                .await;
            return Err(error);
        }
    };
    let data_dir = app
        .path()
        .app_data_dir()
        .map_err(|error| error.to_string())?;
    ensure_owned_directory(&data_dir).map_err(|error| error.to_string())?;
    let state_data_dir = data_dir.clone();
    let state_owner = owner_user_id.clone();
    tauri::async_runtime::spawn_blocking(move || {
        connector_state::ensure_owner_state(&state_data_dir, &state_owner)
    })
    .await
    .map_err(|_| "本地工作区状态准备任务异常退出。".to_owned())??;
    let device = crate::authentication::device::enabled();
    let database = data_dir
        .join(if device {
            "device-agent"
        } else {
            "local-agent"
        })
        .join("agent.sqlite3");
    if let Some(parent) = database.parent() {
        ensure_owned_directory(parent).map_err(|error| error.to_string())?;
    }
    let empty_environment = BTreeMap::new();
    let concurrency_budget = resources.concurrency_budget();
    let host_concurrency = HostConcurrencyConfiguration {
        maximum: concurrency_budget.maximum_host_work_items,
        initial: concurrency_budget.base_host_work_items,
    };
    let mut bootstrap_host = match spawn(
        &executable,
        &database,
        owner_user_id.clone(),
        &empty_environment,
        false,
        host_concurrency,
    )
    .await
    {
        Ok(host) => host,
        Err(error) => {
            manager
                .diagnostics
                .record("host_process_spawn", "failed")
                .await;
            return Err(error.to_string());
        }
    };
    if let Err(error) = health_check(&mut bootstrap_host).await {
        terminate(&mut bootstrap_host).await;
        manager
            .diagnostics
            .record("host_start_handshake", classify_error(&error))
            .await;
        return Err(error);
    }
    manager
        .diagnostics
        .record("host_bootstrap", "synchronizing")
        .await;
    let prepared = match control_plane::synchronize(
        authentication.inner(),
        &mut bootstrap_host,
        &owner_user_id,
    )
    .await
    {
        Ok(prepared) => prepared,
        Err(error) => {
            terminate(&mut bootstrap_host).await;
            manager
                .diagnostics
                .record("host_bootstrap", classify_error(&error))
                .await;
            return Err(error);
        }
    };
    terminate(&mut bootstrap_host).await;
    manager
        .diagnostics
        .record(
            "host_bootstrap",
            if prepared.restored_offline {
                "offline_restored"
            } else {
                "refreshed"
            },
        )
        .await;

    let model_options = prepared.model_options;
    let mut credential_environment = prepared.credential_environment;
    let url;
    let settings;
    let memory = if device {
        settings = authentication
            .model_settings_for_owner(&owner_user_id)
            .await
            .map_err(|err| err.message)?;
        let summary = settings
            .memory_summary_model_config_id
            .as_ref()
            .and_then(|id| {
                let option = model_options.iter().find(|m| m.id == *id)?;
                Some((
                    option.id.as_str(),
                    option.model_config_revision.as_str(),
                    settings.memory_summary_thinking_level.as_deref(),
                ))
            });
        MemoryLaunchConfig::Device {
            source_id: MEMORY_SOURCE_ID,
            summary,
        }
    } else {
        url = memory_base_url()?;
        MemoryLaunchConfig::Remote {
            base_url: &url,
            source_id: MEMORY_SOURCE_ID,
            access_token: &access_token,
        }
    };
    let spawn_result = spawn_with_memory(
        &executable,
        &database,
        owner_user_id,
        &credential_environment,
        true,
        host_concurrency,
        Some(memory),
    )
    .await;
    for credential in credential_environment.values_mut() {
        credential.clear();
    }
    let mut host = match spawn_result {
        Ok(host) => host,
        Err(error) => {
            manager
                .diagnostics
                .record("host_worker_spawn", "failed")
                .await;
            return Err(error);
        }
    };
    if let Err(error) = health_check(&mut host).await {
        terminate(&mut host).await;
        manager
            .diagnostics
            .record("host_worker_handshake", classify_error(&error))
            .await;
        return Err(error);
    }
    if let Err(error) =
        apply_scheduler_pressure(&mut host, manager.current_scheduler_pressure().await).await
    {
        terminate(&mut host).await;
        manager
            .diagnostics
            .record("host_scheduler_pressure", classify_error(&error))
            .await;
        return Err(error);
    }
    let worker_owner_user_id = host.owner_user_id.clone();
    *manager.model_catalog.lock().await = Some((worker_owner_user_id.clone(), model_options));
    *process = Some(host);
    attachment_worker
        .configure(app.clone(), worker_owner_user_id.clone())
        .await;
    terminal_worker
        .configure(app.clone(), worker_owner_user_id)
        .await;
    drop(process);
    let recovery_owner = host_owner_for_recovery(&manager).await;
    if let Some(recovery_owner) = recovery_owner {
        let recovery = recover_agent_team_run_control_journal(
            manager.inner(),
            conversations.inner(),
            &recovery_owner,
        )
        .await;
        manager
            .diagnostics
            .record(
                "team_run_control_recovery",
                if recovery.is_ok() {
                    "completed"
                } else {
                    "pending"
                },
            )
            .await;
    }
    manager
        .diagnostics
        .record("host_start_handshake", "ready")
        .await;
    Ok(HostLifecycleSnapshot::ready())
}

const MEMORY_SOURCE_ID: &str = "chatos";

fn memory_base_url() -> Result<String, String> {
    let configured = std::env::var("CHATOS_MEMORY_BASE_URL")
        .ok()
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(runtime_api_base_url);
    let mut url =
        reqwest::Url::parse(&configured).map_err(|_| "剧情规划历史服务地址无效。".to_string())?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err("剧情规划历史服务地址无效。".to_string());
    }
    if std::env::var("CHATOS_MEMORY_BASE_URL")
        .ok()
        .is_none_or(|value| value.trim().is_empty())
    {
        let prefix = url.path().trim_matches('/').to_owned();
        let path = if prefix.is_empty() {
            "/api/memory".to_owned()
        } else {
            format!("/{prefix}/api/memory")
        };
        url.set_path(&path);
    }
    Ok(url.as_str().trim_end_matches('/').to_owned())
}

async fn apply_scheduler_pressure(
    host: &mut ManagedHost,
    pressure_level: LocalAgentResourcePressureLevel,
) -> Result<(), String> {
    let target_concurrent_work_items = host
        .scheduler
        .as_ref()
        .map(|scheduler| scheduler.target_concurrent_work_items)
        .unwrap_or(1);
    match request(
        host,
        HostCommand::SetSchedulerPressure(SetSchedulerPressureCommand {
            pressure_level,
            target_concurrent_work_items,
        }),
    )
    .await
    .map_err(|error| error.message)?
    {
        HostResult::SchedulerPressureUpdated {
            pressure_level: applied,
            target_concurrent_work_items: applied_target,
            effective_maximum_concurrent_work_items,
        } if applied == pressure_level
            && applied_target == target_concurrent_work_items
            && (1..=16).contains(&effective_maximum_concurrent_work_items) =>
        {
            if let Some(scheduler) = host.scheduler.as_mut() {
                scheduler.pressure_level = applied;
                scheduler.target_concurrent_work_items = applied_target;
                scheduler.effective_maximum_concurrent_work_items =
                    effective_maximum_concurrent_work_items;
            }
            Ok(())
        }
        _ => Err("Local Agent Host scheduler pressure response is invalid.".to_string()),
    }
}

async fn host_owner_for_recovery(manager: &HostManager) -> Option<String> {
    let process = manager.process.lock().await;
    process.as_ref().map(|host| host.owner_user_id.clone())
}

/// Switch a device catalog only after the old Host has stopped accepting work.
/// Release the process mutex between checks so active tools can post their results.
#[tauri::command]
pub async fn reload_device_model_host(app: AppHandle, owner_user_id: String) -> Result<(), String> {
    if !crate::authentication::device::enabled() {
        return Err("未启用本机记忆。".into());
    }
    let auth = app.state::<AuthenticationManager>();
    let generation = auth.session_generation_for_owner(&owner_user_id).await?;
    let manager = app.state::<HostManager>();
    let _refresh = manager.device_refresh.lock().await;
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(90);
    loop {
        auth.require_session_generation(&owner_user_id, generation)
            .await?;
        let mut process = manager.process.lock().await;
        let Some(host) = process.as_mut() else { break };
        if host.owner_user_id != owner_user_id {
            return Err("账号已切换。".into());
        }
        let admission = |accepting_new_work| {
            HostCommand::SetSchedulerAdmission(
                chatos_local_agent_protocol::SetSchedulerAdmissionCommand { accepting_new_work },
            )
        };
        request(host, admission(false))
            .await
            .map_err(|e| e.message)?;
        if let Err(err) = health_check(host).await {
            let _ = request(host, admission(true)).await;
            return Err(err);
        }
        if host.scheduler.as_ref().is_some_and(|s| {
            !s.accepting_new_work
                && s.active_work_items == 0
                && s.active_memory_sync_items == 0
                && s.admission_in_flight_work_items == 0
        }) {
            terminate(host).await;
            *process = None;
            *manager.model_catalog.lock().await = None;
            break;
        }
        if tokio::time::Instant::now() >= deadline {
            let _ = request(host, admission(true)).await;
            return Err("正在运行的任务尚未结束，请在任务结束后刷新。".into());
        }
        drop(process);
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    }
    if !auth
        .model_catalog_for_owner(&owner_user_id)
        .await
        .map_err(|e| e.message)?
        .iter()
        .any(|m| m.enabled && m.has_api_key)
    {
        return Ok(());
    }
    start_local_agent_host(
        app.clone(),
        app.state(),
        app.state(),
        app.state(),
        app.state(),
        app.state(),
        app.state(),
        app.state(),
        app.state(),
        owner_user_id,
    )
    .await
    .map(|_| ())
}

#[tauri::command]
pub async fn stop_local_agent_host(
    manager: State<'_, HostManager>,
    attachment_worker: State<'_, AttachmentToolWorker>,
    terminal_worker: State<'_, TerminalToolWorker>,
    local_terminals: State<'_, LocalTerminalRegistry>,
    plugin_applications: State<'_, PluginApplicationManager>,
) -> Result<HostLifecycleSnapshot, String> {
    manager.diagnostics.record("host_stop", "requested").await;
    attachment_worker.reset().await;
    terminal_worker.reset().await;
    plugin_applications.reset().await;
    local_terminals.reset().await;
    manager.terminate_process().await;
    manager.diagnostics.record("host_stop", "stopped").await;
    Ok(HostLifecycleSnapshot::stopped(
        "Local Agent Host 已停止。",
        false,
    ))
}

pub(crate) fn validate_owner(owner: &str) -> Result<(), String> {
    let trimmed = owner.trim();
    if trimmed.is_empty() || trimmed.len() > 512 || trimmed.chars().any(char::is_control) {
        return Err("ownerUserId is invalid".to_string());
    }
    Ok(())
}

fn host_executable(app: &AppHandle) -> Result<PathBuf, String> {
    if let Some(path) = std::env::var_os("CHATOS_LOCAL_AGENT_HOST_PATH") {
        let path = PathBuf::from(path);
        if path.is_file() {
            return Ok(path);
        }
    }
    let filename = if cfg!(windows) {
        "chatos_local_agent_host.exe"
    } else {
        "chatos_local_agent_host"
    };
    let bundled = app
        .path()
        .resource_dir()
        .map_err(|error| error.to_string())?
        .join(filename);
    if bundled.is_file() {
        return Ok(bundled);
    }
    if let Ok(current_executable) = std::env::current_exe() {
        if let Some(directory) = current_executable.parent() {
            let development = directory.join(filename);
            if development.is_file() {
                return Ok(development);
            }
        }
    }
    Err("Local Agent Host executable is unavailable.".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn owner_validation_rejects_unscoped_or_control_values() {
        assert!(validate_owner("").is_err());
        assert!(validate_owner("user\nother").is_err());
        assert!(validate_owner("user-1").is_ok());
    }

    #[test]
    fn memory_base_url_derives_from_runtime_api_without_credentials() {
        let url = memory_base_url().expect("runtime memory URL");
        assert!(url.ends_with("/api/memory"));
        assert!(!url.contains('@'));
    }

    #[tokio::test]
    async fn shutdown_clears_in_memory_approval_session() {
        let manager = HostManager::default();
        let generation = manager.approval_sessions().generation();
        assert!(manager
            .approval_sessions()
            .insert_if_current(generation, "v2:test-scope".into()));
        manager.shutdown().await;
        assert!(manager.approval_sessions().is_empty());
    }

    #[tokio::test]
    async fn pressure_is_retained_before_the_host_is_started() {
        let manager = HostManager::default();
        manager
            .update_scheduler_pressure(LocalAgentResourcePressureLevel::Serious)
            .await
            .expect("store pressure without a running Host");
        assert_eq!(
            manager.current_scheduler_pressure().await,
            LocalAgentResourcePressureLevel::Serious
        );
    }
}
