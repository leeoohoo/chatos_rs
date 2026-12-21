// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{HostResult, LocalAgentHostCoordinator};
use chatos_local_agent_protocol::{
    DeviceTransferAction as Action, DeviceTransferCommand, DeviceTransferResult as ResultBody,
};
use chatos_memory_core::{
    replica::{recovery_code, Pending, Replica, Transfer},
    Error, Result,
};

pub(super) struct Session {
    pending: Pending,
    credential: Option<String>,
}

impl LocalAgentHostCoordinator {
    /// Only one pending exchange is needed per Host. A new request supersedes
    /// an abandoned one. A late reply can never confirm a different page.
    pub(super) async fn handle_transfer(&self, cmd: &DeviceTransferCommand) -> Result<HostResult> {
        let db = self
            .device_memory
            .as_ref()
            .filter(|d| d.owner() == cmd.tenant_id && d.source() == "chatos")
            .ok_or(Error::Conflict)?;
        let mut result = ResultBody::default();
        let mut session = self.transfer.lock().await;
        match &cmd.action {
            Action::ImportHistory { page } => {
                let cursor = db
                    .migrate_history(serde_json::from_value(page.clone())?)
                    .await?;
                result.status = Some(serde_json::json!({"cursor":cursor}));
            }
            Action::History { query, offset } => {
                result.status = Some(db.archive(query, *offset).await?);
            }
            Action::Generate => result.code = Some(recovery_code()?),
            Action::Apply { response } => {
                let reply: memory_engine_sdk::replication::Response =
                    serde_json::from_value(response.clone())?;
                if session
                    .as_ref()
                    .is_none_or(|s| s.pending.id() != reply.request_id)
                {
                    return Err(Error::Stale);
                }
                let pending = session.take().ok_or(Error::Stale)?;
                result.status = Some(serde_json::to_value(
                    pending.pending.complete(db, reply).await?,
                )?);
                result.credential = pending.credential;
            }
            action => {
                let (device, transfer) = match action {
                    Action::Enroll { code } => Replica::enroll(db, code)?,
                    Action::Exchange { credential } => {
                        (Replica::restore(db, credential)?, Transfer::Exchange)
                    }
                    Action::Revoke { credential, target } => (
                        Replica::restore(db, credential)?,
                        Transfer::Revoke(target.clone()),
                    ),
                    _ => return Err(Error::Invalid("transfer command")),
                };
                let credential = matches!(transfer, Transfer::Enroll(_))
                    .then(|| device.credential())
                    .transpose()?;
                let (packet, pending) = device.begin(db, transfer).await?;
                result.packet = Some(serde_json::to_string(&packet)?);
                *session = Some(Session {
                    pending,
                    credential,
                });
            }
        }
        Ok(HostResult::DeviceTransfer { result })
    }
}
