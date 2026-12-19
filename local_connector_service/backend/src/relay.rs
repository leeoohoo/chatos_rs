// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::{mpsc, oneshot, Mutex};

use crate::managed_config::RelayRuntimeLimits;
use crate::models::LocalConnectorRelayStats;
use crate::relay_signature::PlatformRelaySigner;
use crate::valkey_coordination::{
    DevicePresence, RelayCorrelation, RelaySessionIdentity, ValkeyCoordinator,
};

#[path = "relay_distributed.rs"]
mod distributed;
mod pending;
#[cfg(test)]
mod tests;

const MAX_PENDING_COMPANION_REQUESTS_PER_DEVICE: usize = 8;
const MAX_PENDING_COMPANION_REQUESTS_PER_CLIENT_SESSION: usize = 4;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RelayRequest {
    #[serde(rename = "type")]
    pub message_type: String,
    pub request_id: String,
    pub owner_user_id: String,
    pub device_id: String,
    pub workspace_id: String,
    pub method: String,
    pub path: String,
    pub headers: BTreeMap<String, String>,
    pub body: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub platform_signature: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub platform_signature_key_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub platform_signature_alg: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub platform_timestamp: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub platform_nonce: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RelayResponse {
    pub request_id: String,
    pub status: u16,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    #[serde(default = "default_body")]
    pub body: Value,
}

#[derive(Debug, Deserialize)]
struct InboundRelayResponse {
    #[serde(rename = "type")]
    _message_type: Option<String>,
    request_id: String,
    status: Option<u16>,
    headers: Option<BTreeMap<String, String>>,
    body: Option<Value>,
}

#[derive(Debug)]
pub enum RelayError {
    Offline,
    Timeout,
    RequestEncode(String),
    Signing(String),
    TooManyPendingRequests { device_id: String, limit: usize },
    DuplicateRequestId(String),
    Coordination(String),
    ResponseChannelClosed,
}

#[derive(Clone)]
pub struct ConnectorRelay {
    runtime: Arc<RwLock<RelayRuntimeConfig>>,
    inner: Arc<Mutex<RelayState>>,
    distributed: Option<DistributedRelay>,
}

#[derive(Clone)]
struct DistributedRelay {
    instance_id: String,
    coordinator: ValkeyCoordinator,
    correlation_grace_ttl: Duration,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub(crate) enum InterInstanceRelayMessage {
    Dispatch {
        request: Box<RelayRequest>,
        requester_instance_id: String,
        // A missing deadline is accepted during a rolling upgrade.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expires_at_unix_ms: Option<i64>,
    },
    Response {
        response: RelayResponse,
    },
}

#[derive(Clone)]
struct RelayRuntimeConfig {
    limits: RelayRuntimeLimits,
    signer: Option<Arc<PlatformRelaySigner>>,
}

impl Default for ConnectorRelay {
    fn default() -> Self {
        Self::new(None, RelayRuntimeLimits::default())
    }
}

#[derive(Default)]
struct RelayState {
    sessions: HashMap<String, ActiveConnectorSession>,
    pending: pending::PendingRequests,
}

impl RelayState {
    fn matches_session(&self, device: &str, expected: &ActiveConnectorSession) -> bool {
        self.sessions.get(device).is_some_and(|current| {
            current.session_id == expected.session_id
                && current.owner_user_id == expected.owner_user_id
                && current.outbound.same_channel(&expected.outbound)
        })
    }
}

#[derive(Clone)]
struct ActiveConnectorSession {
    owner_user_id: String,
    session_id: String,
    outbound: mpsc::Sender<String>,
}

struct PendingRelayRequest {
    registration: u64,
    source: RelaySessionIdentity,
    class: PendingRelayClass,
    expires_at: Instant,
    sender: oneshot::Sender<RelayResponse>,
}

#[derive(Clone)]
enum PendingRelayClass {
    Companion { client_session_id: String },
}

struct PendingRequestCleanupGuard {
    relay: ConnectorRelay,
    request_id: String,
    registration: u64,
    deadline: Instant,
    registered: bool,
}

impl Drop for PendingRequestCleanupGuard {
    fn drop(&mut self) {
        let request_id = self.request_id.clone();
        let registration = self.registration;
        let remove = move |state: &mut RelayState| {
            // A cancelled or reaped request must not remove a later reuse of its ID.
            if state
                .pending
                .get(&request_id)
                .is_some_and(|p| p.registration == registration)
            {
                state.pending.remove(&request_id);
            }
        };
        let runtime = tokio::runtime::Handle::try_current().ok();
        if let Ok(mut state) = self.relay.inner.try_lock() {
            remove(&mut state);
        } else if let Some(runtime) = &runtime {
            let inner = self.relay.inner.clone();
            runtime.spawn(async move { remove(&mut *inner.lock().await) });
        }
        // Valkey cleanup cannot extend the caller's deadline. A registration
        // that timed out before acknowledgment has its own bounded TTL.
        if self.registered {
            if let (Some(runtime), Some(distributed)) = (runtime, self.relay.distributed.clone()) {
                let id = self.request_id.clone();
                runtime.spawn(async move {
                    let _ = distributed
                        .coordinator
                        .delete_relay_correlation(&id, &distributed.instance_id)
                        .await;
                });
            }
        }
    }
}

impl ActiveConnectorSession {
    fn relay_identity(&self, device_id: &str) -> RelaySessionIdentity {
        RelaySessionIdentity {
            owner_user_id: self.owner_user_id.clone(),
            device_id: device_id.to_string(),
            session_id: self.session_id.clone(),
        }
    }
}

impl ConnectorRelay {
    pub(crate) fn new(
        signer: Option<Arc<PlatformRelaySigner>>,
        limits: RelayRuntimeLimits,
    ) -> Self {
        Self {
            runtime: Arc::new(RwLock::new(RelayRuntimeConfig { limits, signer })),
            inner: Arc::new(Mutex::new(RelayState::default())),
            distributed: None,
        }
    }

    pub(crate) fn new_distributed(
        signer: Option<Arc<PlatformRelaySigner>>,
        limits: RelayRuntimeLimits,
        instance_id: String,
        coordinator: ValkeyCoordinator,
        correlation_grace_ttl: Duration,
    ) -> Self {
        Self {
            runtime: Arc::new(RwLock::new(RelayRuntimeConfig { limits, signer })),
            inner: Arc::new(Mutex::new(RelayState::default())),
            distributed: Some(DistributedRelay {
                instance_id,
                coordinator,
                correlation_grace_ttl,
            }),
        }
    }

    pub(crate) fn update_runtime_config(
        &self,
        signer: Option<Arc<PlatformRelaySigner>>,
        limits: RelayRuntimeLimits,
    ) {
        let mut runtime = self
            .runtime
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *runtime = RelayRuntimeConfig { limits, signer };
    }

    pub(crate) fn active_signer(&self) -> Option<Arc<PlatformRelaySigner>> {
        self.runtime_config().signer
    }

    pub async fn register_session(
        &self,
        device_id: String,
        owner_user_id: String,
        session_id: String,
        outbound: mpsc::Sender<String>,
    ) {
        let mut inner = self.inner.lock().await;
        let replacement = ActiveConnectorSession {
            owner_user_id,
            session_id,
            outbound,
        };
        if inner.matches_session(&device_id, &replacement) {
            return;
        }
        if let Some(previous) = inner.sessions.insert(device_id.clone(), replacement) {
            let failed = inner
                .pending
                .take_session(&previous.relay_identity(&device_id));
            drop(inner);
            pending::fail_offline(failed);
        }
    }

    pub async fn unregister_session(&self, device_id: &str, session_id: &str) {
        let mut inner = self.inner.lock().await;
        let Some(session) = inner
            .sessions
            .get(device_id)
            .filter(|s| s.session_id == session_id)
        else {
            return;
        };
        let source = session.relay_identity(device_id);
        inner.sessions.remove(device_id);
        let failed = inner.pending.take_session(&source);
        drop(inner);
        pending::fail_offline(failed);
    }

    pub async fn has_active_session(
        &self,
        owner_user_id: &str,
        device_id: &str,
    ) -> Result<bool, RelayError> {
        if self.local_session(device_id, owner_user_id).await.is_some() {
            return Ok(true);
        }
        let Some(distributed) = self.distributed.as_ref() else {
            return Ok(false);
        };
        let Some(presence) = distributed
            .coordinator
            .device_presence(device_id)
            .await
            .map_err(RelayError::Coordination)?
        else {
            return Ok(false);
        };
        Ok(presence.owner_user_id == owner_user_id
            && presence.instance_id != distributed.instance_id)
    }

    pub async fn dispatch_companion(
        &self,
        request: RelayRequest,
        timeout_duration: Duration,
        client_session_id: &str,
    ) -> Result<RelayResponse, RelayError> {
        self.dispatch_with_class(
            request,
            timeout_duration,
            PendingRelayClass::Companion {
                client_session_id: client_session_id.to_string(),
            },
        )
        .await
    }

    async fn dispatch_with_class(
        &self,
        request: RelayRequest,
        timeout_duration: Duration,
        class: PendingRelayClass,
    ) -> Result<RelayResponse, RelayError> {
        let deadline = Instant::now() + timeout_duration;
        let result = tokio::time::timeout_at(
            deadline.into(),
            self.dispatch_until(request, class, deadline),
        )
        .await
        .map_err(|_| RelayError::Timeout)?;
        // A ready future can win the poll at the same time as the timer.
        if Instant::now() >= deadline {
            return Err(RelayError::Timeout);
        }
        result
    }

    async fn dispatch_until(
        &self,
        request: RelayRequest,
        class: PendingRelayClass,
        deadline: Instant,
    ) -> Result<RelayResponse, RelayError> {
        let request = self.sign_request(request)?;
        // Select the local session and reserve its quota in one critical
        // section, so a concurrent reconnect cannot orphan a new waiter.
        let limit = self.runtime_config().limits.max_pending_requests_per_device;
        let mut inner = self.inner.lock().await;
        let (pending, session, remote) = if let Some(local) = inner
            .sessions
            .get(&request.device_id)
            .filter(|session| session.owner_user_id == request.owner_user_id)
            .cloned()
        {
            let source = local.relay_identity(&request.device_id);
            let pending =
                inner
                    .pending
                    .insert(&request.request_id, source, class, deadline, limit)?;
            drop(inner);
            (pending, Some(local), None)
        } else {
            drop(inner);
            let remote = self.remote_presence_for_request(&request).await?;
            let pending = self
                .insert_pending_request(
                    &request.request_id,
                    remote.relay_identity(),
                    class,
                    deadline,
                )
                .await?;
            (pending, None, Some(remote))
        };
        let (mut receiver, registration) = pending;
        let mut cleanup = PendingRequestCleanupGuard {
            relay: self.clone(),
            request_id: request.request_id.clone(),
            registration,
            deadline,
            registered: false,
        };
        if let Some(session) = session {
            let text = serde_json::to_string(&request)
                .map_err(|e| RelayError::RequestEncode(e.to_string()))?;
            // Reserving capacity is cancellable. Never commit a late send,
            // even if capacity and the timeout become ready together.
            let permit = tokio::select! {
                biased;
                response = &mut receiver => return response.map_err(|_| RelayError::ResponseChannelClosed),
                permit = session.outbound.reserve() => permit.map_err(|_| RelayError::Offline)?,
            };
            let inner = self.inner.lock().await;
            if Instant::now() >= deadline {
                return Err(RelayError::Timeout);
            }
            if !inner.matches_session(&request.device_id, &session) {
                return Err(RelayError::Offline);
            }
            permit.send(text);
        } else {
            self.publish_dispatch(request, remote.ok_or(RelayError::Offline)?, &mut cleanup)
                .await?;
        }
        let response = receiver
            .await
            .map_err(|_| RelayError::ResponseChannelClosed)?;
        // The instance subscriber deletes the correlation on receipt.
        cleanup.registered = false;
        Ok(response)
    }

    pub async fn stats(&self) -> LocalConnectorRelayStats {
        let runtime = self.runtime_config();
        let inner = self.inner.lock().await;
        LocalConnectorRelayStats {
            active_device_sessions: inner.sessions.len(),
            pending_relay_requests: inner.pending.len(),
            max_pending_requests_per_device: runtime.limits.max_pending_requests_per_device,
            relay_signing_enabled: runtime.signer.is_some(),
        }
    }

    fn sign_request(&self, mut request: RelayRequest) -> Result<RelayRequest, RelayError> {
        if let Some(signer) = self.runtime_config().signer {
            signer
                .sign_request(&mut request)
                .map_err(RelayError::Signing)?;
        }
        Ok(request)
    }
}

impl RelayError {
    pub fn message(&self) -> String {
        match self {
            Self::Offline => "Local Connector is offline".to_string(),
            Self::Timeout => "Local Connector relay request timed out".to_string(),
            Self::RequestEncode(err) => {
                format!("encode Local Connector relay request failed: {err}")
            }
            Self::Signing(err) => format!("sign Local Connector relay request failed: {err}"),
            Self::TooManyPendingRequests { device_id, limit } => format!(
                "too many Local Connector relay requests are pending for device {device_id} (limit: {limit})"
            ),
            Self::DuplicateRequestId(request_id) => {
                format!("duplicate Local Connector relay request id: {request_id}")
            }
            Self::Coordination(err) => {
                format!("Local Connector distributed relay coordination failed: {err}")
            }
            Self::ResponseChannelClosed => {
                "Local Connector relay response channel closed".to_string()
            }
        }
    }
}

fn default_body() -> Value {
    Value::Null
}

#[cfg(test)]
mod pending_tests;
