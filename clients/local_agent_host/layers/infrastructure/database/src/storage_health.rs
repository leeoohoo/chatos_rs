// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::ClientStorageError;
use std::sync::{Arc, OnceLock};

pub(super) fn postgres_error(error: sqlx::Error) -> ClientStorageError {
    match error
        .as_database_error()
        .and_then(|err| err.code())
        .as_deref()
    {
        Some("XX001" | "XX002") => ClientStorageError::MaintenanceRequired(error.to_string()),
        Some("55P03" | "40001" | "40P01") => {
            ClientStorageError::WriteUnavailable(error.to_string())
        }
        _ => ClientStorageError::database(error),
    }
}

/// One fault state per open store, shared by its reader and writer pools.
/// A fresh open must pass startup checks before writes can resume.
#[derive(Clone, Debug, Default)]
pub(super) struct StorageHealth(Arc<OnceLock<String>>);

impl StorageHealth {
    pub(super) fn check(&self) -> Result<(), ClientStorageError> {
        match self.0.get() {
            Some(reason) => Err(ClientStorageError::MaintenanceRequired(reason.clone())),
            None => Ok(()),
        }
    }

    pub(super) fn observe(&self, error: &ClientStorageError) {
        if let ClientStorageError::MaintenanceRequired(reason) = error {
            self.0.get_or_init(|| reason.clone());
        }
    }

    pub(super) fn write_error(&self, error: sqlx::Error) -> ClientStorageError {
        let error = postgres_error(error);
        self.observe(&error);
        error
    }
}
