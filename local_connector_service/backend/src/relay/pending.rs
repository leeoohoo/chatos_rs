// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use std::collections::{BTreeSet, HashSet};

/// Mutate the request and its quota/expiry indexes under the same RelayState lock.
#[derive(Default)]
pub(super) struct PendingRequests {
    next_registration: u64,
    entries: HashMap<String, PendingRelayRequest>,
    by_device: HashMap<String, HashSet<String>>,
    by_client: HashMap<String, usize>,
    deadlines: BTreeSet<(Instant, String)>,
}

impl PendingRequests {
    pub(super) fn get(&self, id: &str) -> Option<&PendingRelayRequest> {
        self.entries.get(id)
    }

    pub(super) fn len(&self) -> usize {
        self.entries.len()
    }

    pub(super) fn insert(
        &mut self,
        id: &str,
        source: RelaySessionIdentity,
        class: PendingRelayClass,
        expires_at: Instant,
        device_limit: usize,
    ) -> Result<(oneshot::Receiver<RelayResponse>, u64), RelayError> {
        if self.entries.contains_key(id) {
            return Err(RelayError::DuplicateRequestId(id.to_owned()));
        }
        let PendingRelayClass::Companion { client_session_id } = &class;
        let device_count = self
            .by_device
            .get(&source.device_id)
            .map_or(0, HashSet::len);
        let client_count = self.by_client.get(client_session_id).copied().unwrap_or(0);
        let exceeded = |limit| RelayError::TooManyPendingRequests {
            device_id: source.device_id.clone(),
            limit,
        };
        // The relay accepts only Companion requests. Preserve the configured
        // device limit's precedence and the global client-session quota.
        if device_count >= device_limit {
            return Err(exceeded(device_limit));
        }
        if device_count >= MAX_PENDING_COMPANION_REQUESTS_PER_DEVICE {
            return Err(exceeded(MAX_PENDING_COMPANION_REQUESTS_PER_DEVICE));
        }
        if client_count >= MAX_PENDING_COMPANION_REQUESTS_PER_CLIENT_SESSION {
            return Err(exceeded(MAX_PENDING_COMPANION_REQUESTS_PER_CLIENT_SESSION));
        }
        self.by_device
            .entry(source.device_id.clone())
            .or_default()
            .insert(id.to_owned());
        *self.by_client.entry(client_session_id.clone()).or_default() += 1;
        self.deadlines.insert((expires_at, id.to_owned()));
        let registration = self.next_registration;
        self.next_registration = self.next_registration.wrapping_add(1);
        let (sender, receiver) = oneshot::channel();
        self.entries.insert(
            id.to_owned(),
            PendingRelayRequest {
                registration,
                source,
                class,
                expires_at,
                sender,
            },
        );
        Ok((receiver, registration))
    }

    pub(super) fn remove(&mut self, id: &str) -> Option<PendingRelayRequest> {
        let entry = self.remove_entry(id)?;
        self.deadlines.remove(&(entry.expires_at, id.to_owned()));
        Some(entry)
    }

    fn remove_entry(&mut self, id: &str) -> Option<PendingRelayRequest> {
        let entry = self.entries.remove(id)?;
        if let Some(ids) = self.by_device.get_mut(&entry.source.device_id) {
            ids.remove(id);
            if ids.is_empty() {
                self.by_device.remove(&entry.source.device_id);
            }
        }
        let PendingRelayClass::Companion { client_session_id } = &entry.class;
        if let Some(count) = self.by_client.get_mut(client_session_id) {
            *count -= 1;
            if *count == 0 {
                self.by_client.remove(client_session_id);
            }
        }
        Some(entry)
    }

    pub(super) fn take_session(
        &mut self,
        source: &RelaySessionIdentity,
    ) -> Vec<(String, oneshot::Sender<RelayResponse>)> {
        let ids = self
            .by_device
            .get(&source.device_id)
            .into_iter()
            .flatten()
            .filter(|id| {
                self.entries
                    .get(*id)
                    .is_some_and(|entry| &entry.source == source)
            })
            .cloned()
            .collect::<Vec<_>>();
        ids.into_iter()
            .filter_map(|id| self.remove(&id).map(|entry| (id, entry.sender)))
            .collect()
    }

    pub(super) fn take_expired(&mut self, now: Instant) -> Vec<PendingRelayRequest> {
        let mut expired = Vec::new();
        while self
            .deadlines
            .first()
            .is_some_and(|(deadline, _)| *deadline <= now)
        {
            let Some((_, id)) = self.deadlines.pop_first() else {
                break;
            };
            if let Some(entry) = self.remove_entry(&id) {
                expired.push(entry);
            }
        }
        expired
    }
}

pub(super) fn fail_offline(waiters: Vec<(String, oneshot::Sender<RelayResponse>)>) {
    for (request_id, sender) in waiters {
        let _ = sender.send(RelayResponse {
            request_id,
            status: 503,
            headers: BTreeMap::new(),
            body: serde_json::json!({"error": "Local Connector went offline before responding"}),
        });
    }
}
