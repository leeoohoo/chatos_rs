// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{encode_bounded_response, HostResponseEnvelope, HostTransportError};
use std::{io, sync::Arc};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

/// Per connection and per direction. Reserve room for an entire message
/// before allocating, then return the unused portion. This avoids several
/// encoders holding partial reservations while waiting for one another.
#[derive(Clone)]
pub(super) struct MessageBudget {
    bytes: Arc<Semaphore>,
    maximum: u32,
}

pub(super) struct QueuedResponse {
    pub body: Box<[u8]>,
    _bytes: OwnedSemaphorePermit,
}

impl MessageBudget {
    pub fn new(maximum: usize) -> Result<Self, HostTransportError> {
        if maximum == 0 || maximum > super::LOCAL_AGENT_MAX_MESSAGE_BYTES {
            return Err(HostTransportError::FrameTooLarge);
        }
        Ok(Self {
            bytes: Arc::new(Semaphore::new(2 * maximum)),
            maximum: maximum as u32,
        })
    }

    pub async fn reserve(&self) -> Result<OwnedSemaphorePermit, HostTransportError> {
        Arc::clone(&self.bytes)
            .acquire_many_owned(self.maximum)
            .await
            .map_err(|_| io::Error::other("IPC byte limiter closed").into())
    }

    pub async fn wait_for_capacity(&self) -> Result<(), HostTransportError> {
        drop(self.reserve().await?);
        Ok(())
    }

    pub async fn encode(
        &self,
        response: HostResponseEnvelope,
    ) -> Result<QueuedResponse, HostTransportError> {
        let reservation = self.reserve().await?;
        let body = encode_bounded_response(response, self.maximum as usize)?.into_boxed_slice();
        let bytes = retain_bytes(reservation, body.len())?;
        Ok(QueuedResponse {
            body,
            _bytes: bytes,
        })
    }
}

pub(super) fn retain_bytes(
    mut reserved: OwnedSemaphorePermit,
    length: usize,
) -> Result<OwnedSemaphorePermit, HostTransportError> {
    reserved
        .split(length)
        .ok_or(HostTransportError::FrameTooLarge)
}
