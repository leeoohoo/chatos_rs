// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{device, AuthenticationManager, HostManager};
use chatos_local_agent_protocol::{
    DeviceTransferAction as Action, DeviceTransferCommand, DeviceTransferResult, HostCommand,
    HostResult,
};
use serde::Deserialize;
use serde_json::{json, Value};
use tauri::{AppHandle, Manager, State};
use tokio::sync::Mutex;

static EXCHANGE: Mutex<()> = Mutex::const_new(());
const FAILURE: &str = "加密同步未完成，本机数据已保留。";

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub(crate) enum Operation {
    Inspect,
    Generate,
    Enroll { code: String },
    Exchange,
    Disconnect,
    Revoke { target: String },
}

#[cfg(any(target_os = "windows", target_os = "macos"))]
fn credential(owner: &str, update: Option<&str>) -> Result<Option<String>, String> {
    use sha2::{Digest, Sha256};
    let id = format!(
        "{:x}",
        Sha256::digest(format!("{}\0{}", super::runtime_api_base_url(), owner))
    );
    let entry = keyring::Entry::new("com.chatos.memory-sync.v1", &id).map_err(|_| FAILURE)?;
    match update {
        Some("") => match entry.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(None),
            Err(_) => Err(FAILURE.into()),
        },
        Some(value) => {
            entry.set_password(value).map_err(|_| FAILURE)?;
            Ok(Some(value.into()))
        }
        None => match entry.get_password() {
            Ok(value) => Ok(Some(value)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(_) => Err(FAILURE.into()),
        },
    }
}
#[cfg(not(any(target_os = "windows", target_os = "macos")))]
fn credential(_owner: &str, _update: Option<&str>) -> Result<Option<String>, String> {
    Err(FAILURE.into())
}

async fn command(
    host: &HostManager,
    owner: &str,
    action: Action,
) -> Result<DeviceTransferResult, String> {
    let cmd = HostCommand::DeviceTransfer(DeviceTransferCommand {
        tenant_id: owner.into(),
        action,
    });
    match host.execute(cmd).await? {
        HostResult::DeviceTransfer { result } => Ok(result),
        _ => Err(FAILURE.into()),
    }
}
async fn run(
    auth: &AuthenticationManager,
    host: &HostManager,
    owner: &str,
    op: Operation,
) -> Result<Value, String> {
    if !device::enabled() {
        return Err(FAILURE.into());
    }
    let generation = auth.session_generation_for_owner(owner).await?;
    let _guard = EXCHANGE.lock().await;
    auth.require_session_generation(owner, generation).await?;
    if matches!(op, Operation::Disconnect) {
        credential(owner, Some(""))?;
        return Ok(json!({"enabled":false}));
    }
    let mut saved = credential(owner, None)?;
    match op {
        Operation::Inspect => return Ok(json!({"enabled":saved.is_some()})),
        Operation::Generate if saved.is_none() => {
            let code = command(host, owner, Action::Generate)
                .await?
                .code
                .ok_or(FAILURE)?;
            auth.require_session_generation(owner, generation).await?;
            return Ok(json!({"enabled":false,"code":code}));
        }
        _ => {}
    }
    let mut status = None;
    for page in 0..8 {
        let action = match (&op, saved.as_ref()) {
            (Operation::Enroll { code }, None) if page == 0 => Action::Enroll {
                code: code.trim().into(),
            },
            (Operation::Revoke { target }, Some(key)) => Action::Revoke {
                credential: key.clone(),
                target: target.clone(),
            },
            (Operation::Exchange | Operation::Enroll { .. }, Some(key)) => Action::Exchange {
                credential: key.clone(),
            },
            (Operation::Exchange, None) => break,
            _ => return Err(FAILURE.into()),
        };
        let packet = command(host, owner, action).await?.packet.ok_or(FAILURE)?;
        auth.require_session_generation(owner, generation).await?;
        let token = auth.access_token_for_owner(owner).await?;
        let response = auth.client.exchange_device_packet(&token, &packet).await?;
        auth.require_session_generation(owner, generation).await?;
        let result = command(host, owner, Action::Apply { response }).await?;
        auth.require_session_generation(owner, generation).await?;
        let progress = result.status.ok_or(FAILURE)?;
        let more = progress["more"] == true;
        status = Some(progress);
        if let Some(key) = result.credential {
            saved = credential(owner, Some(&key))?;
        } else if !more || matches!(op, Operation::Revoke { .. }) {
            break;
        }
    }
    Ok(json!({"enabled":saved.is_some(),"status":status}))
}

static MIGRATE: Mutex<()> = Mutex::const_new(());

#[tauri::command]
pub(crate) async fn device_history(
    authentication: State<'_, AuthenticationManager>,
    host: State<'_, HostManager>,
    owner_user_id: String,
    migrate: bool,
    query: String,
    offset: u32,
) -> Result<Value, String> {
    let owner = &owner_user_id;
    if !device::enabled() {
        return Err("请先启用本机记忆。".into());
    }
    let generation = authentication.session_generation_for_owner(owner).await?;
    if migrate {
        let _guard = MIGRATE.try_lock().map_err(|_| "正在导入旧历史。")?;
        let mut cursor = Value::Null;
        loop {
            authentication
                .require_session_generation(owner, generation)
                .await?;
            let token = authentication.access_token_for_owner(owner).await?;
            let page = authentication
                .client
                .history_page(&token, owner, cursor)
                .await?;
            authentication
                .require_session_generation(owner, generation)
                .await?;
            let result = command(&host, owner, Action::ImportHistory { page }).await?;
            cursor = result
                .status
                .and_then(|s| s.get("cursor").cloned())
                .ok_or("历史归档校验失败。")?;
            if cursor.is_null() {
                break;
            }
        }
    }
    authentication
        .require_session_generation(owner, generation)
        .await?;
    let page = command(&host, owner, Action::History { query, offset }).await?;
    authentication
        .require_session_generation(owner, generation)
        .await?;
    page.status.ok_or_else(|| "无法读取本机归档。".into())
}

#[tauri::command]
pub(crate) async fn device_memory_sync(
    authentication: State<'_, AuthenticationManager>,
    host: State<'_, HostManager>,
    owner_user_id: String,
    operation: Operation,
) -> Result<Value, String> {
    run(&authentication, &host, &owner_user_id, operation).await
}

pub(crate) fn start(app: AppHandle) {
    if !device::enabled() {
        return;
    }
    tauri::async_runtime::spawn(async move {
        loop {
            tokio::time::sleep(std::time::Duration::from_secs(60)).await;
            let auth = app.state::<AuthenticationManager>();
            let owner = auth.state.lock().await.user_id.clone();
            if let Some(owner) = owner {
                let _ = run(
                    &auth,
                    &app.state::<HostManager>(),
                    &owner,
                    Operation::Exchange,
                )
                .await;
            }
        }
    });
}
