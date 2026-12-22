// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, PgResultExt, PostgresClientStorage};
use sqlx::{pool::PoolConnection, PgConnection, Postgres};
use std::{
    ops::{Deref, DerefMut},
    panic::Location,
    time::{Duration, Instant},
};
use tokio::sync::watch;

const SLOW_WRITE: Duration = Duration::from_secs(1);

/// Owns the pool permit throughout BEGIN, the business body and completion.
/// Raw SQL transactions are not tracked by SQLx's Transaction RAII machinery.
pub(crate) struct WriteConnection {
    connection: Option<PoolConnection<Postgres>>,
    needs_rollback: bool,
    health: super::storage_health::StorageHealth,
    runtime: tokio::runtime::Handle,
    memory_outbox_activity: watch::Sender<u64>,
    memory_outbox_revision_before: Option<i64>,
    operation: &'static Location<'static>,
    writer_acquired: Instant,
    transaction_started: Option<Instant>,
}

impl Deref for WriteConnection {
    type Target = PgConnection;

    fn deref(&self) -> &Self::Target {
        self.connection.as_ref().expect("owned write connection")
    }
}

impl DerefMut for WriteConnection {
    fn deref_mut(&mut self) -> &mut Self::Target {
        self.connection.as_mut().expect("owned write connection")
    }
}

/// Constructed BEFORE spawning cleanup, so even an unpolled/dropped cleanup
/// future closes the handle instead of returning an uncertain transaction.
struct PendingRollback {
    connection: Option<PoolConnection<Postgres>>,
    clean: bool,
    runtime: tokio::runtime::Handle,
}

impl PendingRollback {
    async fn run(mut self) {
        self.clean = sqlx::query("ROLLBACK")
            .execute(&mut **self.connection.as_mut().expect("owned cleanup connection"))
            .await
            .is_ok();
    }
}

impl Drop for PendingRollback {
    fn drop(&mut self) {
        // PoolConnection's own destructor needs a runtime even if this future
        // is discarded before first poll or outside the runtime's enter scope.
        let _entered = self.runtime.enter();
        if let Some(mut connection) = self.connection.take() {
            if !self.clean {
                connection.close_on_drop();
            }
            drop(connection);
        }
    }
}

impl Drop for WriteConnection {
    fn drop(&mut self) {
        let held = self.writer_acquired.elapsed();
        if held >= SLOW_WRITE {
            eprintln!(
                "Local Agent PostgreSQL writer held operation={} writer_ms={} transaction_ms={:?}",
                self.operation,
                held.as_millis(),
                self.transaction_started
                    .map(|started| started.elapsed().as_millis()),
            );
        }
        let Some(connection) = self.connection.take() else {
            return;
        };
        let _entered = self.runtime.enter();
        if !self.needs_rollback {
            drop(connection);
            return; // A confirmed-clean handle returns to its pool normally.
        }
        let pending = PendingRollback {
            connection: Some(connection),
            clean: false,
            runtime: self.runtime.clone(),
        };
        // Keep the pool permit checked out until cleanup is confirmed.
        // PostgreSQL serializes this ROLLBACK behind an in-flight BEGIN/body
        // statement even when its original Rust future was cancelled. If the
        // runtime is shutting down, dropping the future retires the handle.
        self.runtime.spawn(pending.run());
    }
}

/// Uncertain completion still retires the handle, preserving the stricter
/// COMMIT/ROLLBACK cancellation policy rather than inferring commit outcome.
struct WriteCompletion<'a> {
    connection: &'a mut WriteConnection,
    clean: bool,
}

impl Drop for WriteCompletion<'_> {
    fn drop(&mut self) {
        if !self.clean {
            self.connection
                .connection
                .as_mut()
                .expect("owned write connection")
                .close_on_drop();
        }
        // Either clean, or already set to close (which rolls back uncommitted
        // data). No second asynchronous cleanup is needed in either case.
        self.connection.needs_rollback = false;
    }
}

impl PostgresClientStorage {
    #[track_caller]
    pub(crate) fn acquire_write(
        &self,
    ) -> impl std::future::Future<Output = Result<WriteConnection, ClientStorageError>> + '_ {
        let operation = Location::caller();
        async move {
            self.health.check()?;
            let runtime =
                tokio::runtime::Handle::try_current().map_err(ClientStorageError::database)?;
            let started = Instant::now();
            let connection = self.write_pool.acquire().await;
            if started.elapsed() >= SLOW_WRITE {
                eprintln!(
                    "Local Agent PostgreSQL write queue operation={operation} wait_ms={} acquired={}",
                    started.elapsed().as_millis(),
                    connection.is_ok(),
                );
            }
            let connection = connection.map_err(|error| match error {
                sqlx::Error::PoolTimedOut => {
                    ClientStorageError::WriteUnavailable(error.to_string())
                }
                error => self.health.write_error(error),
            })?;
            // The previous writer may have failed while this one was queued.
            self.health.check()?;
            Ok(WriteConnection {
                health: self.health.clone(),
                connection: Some(connection),
                needs_rollback: false,
                runtime,
                memory_outbox_activity: self.memory_outbox_activity.clone(),
                memory_outbox_revision_before: None,
                operation,
                writer_acquired: Instant::now(),
                transaction_started: None,
            })
        }
    }

    pub(crate) async fn begin_write(
        connection: &mut WriteConnection,
    ) -> Result<(), ClientStorageError> {
        connection.needs_rollback = true;
        sqlx::query("BEGIN").execute(&mut **connection).await.db()?;
        connection.transaction_started = Some(Instant::now());
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended(current_schema()::text, 0))")
            .execute(&mut **connection)
            .await
            .db()?;
        connection.memory_outbox_revision_before = Some(
            sqlx::query_scalar(
                "SELECT revision FROM local_memory_outbox_activity WHERE singleton = 1",
            )
            .fetch_one(&mut **connection)
            .await
            .db()?,
        );
        Ok(())
    }

    pub(crate) async fn finish_write<T>(
        connection: &mut WriteConnection,
        result: Result<T, ClientStorageError>,
    ) -> Result<T, ClientStorageError> {
        // A reader can report corruption while a write transaction is open.
        let result = result.and_then(|value| connection.health.check().map(|()| value));
        let (result, memory_outbox_changed) =
            match (result, connection.memory_outbox_revision_before.take()) {
                (Ok(value), Some(before)) => {
                    match sqlx::query_scalar::<_, i64>(
                        "SELECT revision FROM local_memory_outbox_activity WHERE singleton = 1",
                    )
                    .fetch_one(&mut **connection)
                    .await
                    .db()
                    {
                        Ok(after) => (Ok(value), after != before),
                        Err(error) => (Err(error), false),
                    }
                }
                (result, _) => (result, false),
            };
        let mut completion = WriteCompletion {
            connection,
            clean: false,
        };
        let error = match result {
            Ok(value) => {
                match sqlx::query("COMMIT")
                    .execute(&mut **completion.connection)
                    .await
                    .db()
                {
                    Ok(_) => {
                        completion.clean = true;
                        if memory_outbox_changed {
                            completion
                                .connection
                                .memory_outbox_activity
                                .send_modify(|revision| *revision = revision.wrapping_add(1));
                        }
                        return Ok(value);
                    }
                    Err(error) => error,
                }
            }
            Err(error) => error,
        };
        completion.connection.health.observe(&error);
        // A failed COMMIT (e.g. deferred foreign keys) can leave the entire
        // transaction open. Preserve the original error, not a cleanup error.
        completion.clean = sqlx::query("ROLLBACK")
            .execute(&mut **completion.connection)
            .await
            .is_ok();
        Err(error)
    }
}
