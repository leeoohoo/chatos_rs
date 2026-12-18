// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, SqliteClientStorage, SqliteResultExt};
use sqlx::{pool::PoolConnection, Sqlite, SqliteConnection};
use std::{
    ops::{Deref, DerefMut},
    panic::Location,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::{Duration, Instant},
};
use tokio::sync::watch;

const SQLITE_BUSY: i32 = 5;
const SQLITE_PRIMARY_RESULT_CODE_MASK: i32 = 0xff;
const WRITE_LOCK_RETRY_DELAYS: [Duration; 2] =
    [Duration::from_millis(50), Duration::from_millis(200)];
const SLOW_WRITE: Duration = Duration::from_secs(1);

/// Owns the pool permit throughout BEGIN, the business body and completion.
/// Raw SQL transactions are not tracked by SQLx's Transaction RAII machinery.
pub(crate) struct WriteConnection {
    connection: Option<PoolConnection<Sqlite>>,
    needs_rollback: bool,
    runtime: tokio::runtime::Handle,
    memory_outbox_activity: watch::Sender<u64>,
    memory_outbox_revision_tracking: Arc<AtomicBool>,
    memory_outbox_revision_before: Option<i64>,
    operation: &'static Location<'static>,
    writer_acquired: Instant,
    transaction_started: Option<Instant>,
}

impl Deref for WriteConnection {
    type Target = SqliteConnection;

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
    connection: Option<PoolConnection<Sqlite>>,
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
                "Local Agent SQLite writer held operation={} writer_ms={} transaction_ms={:?}",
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
        // SQLite serializes this ROLLBACK behind an in-flight BEGIN/body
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

impl SqliteClientStorage {
    #[track_caller]
    pub(crate) fn acquire_write(
        &self,
    ) -> impl std::future::Future<Output = Result<WriteConnection, ClientStorageError>> + '_ {
        let operation = Location::caller();
        async move {
            let runtime =
                tokio::runtime::Handle::try_current().map_err(ClientStorageError::database)?;
            let started = Instant::now();
            let connection = self.write_pool.acquire().await;
            if started.elapsed() >= SLOW_WRITE {
                eprintln!(
                    "Local Agent SQLite write queue operation={operation} wait_ms={} acquired={}",
                    started.elapsed().as_millis(),
                    connection.is_ok(),
                );
            }
            let connection = connection.map_err(|error| match error {
                sqlx::Error::PoolTimedOut => {
                    ClientStorageError::WriteUnavailable(error.to_string())
                }
                error => ClientStorageError::database(error),
            })?;
            Ok(WriteConnection {
                connection: Some(connection),
                needs_rollback: false,
                runtime,
                memory_outbox_activity: self.memory_outbox_activity.clone(),
                memory_outbox_revision_tracking: Arc::clone(&self.memory_outbox_revision_tracking),
                memory_outbox_revision_before: None,
                operation,
                writer_acquired: Instant::now(),
                transaction_started: None,
            })
        }
    }

    pub(crate) async fn begin_immediate(
        connection: &mut WriteConnection,
    ) -> Result<(), ClientStorageError> {
        let mut retry_delays = WRITE_LOCK_RETRY_DELAYS.into_iter();
        loop {
            // Arm before dispatch: the SQLite worker can finish BEGIN after
            // the awaiting task has been cancelled.
            connection.needs_rollback = true;
            let Err(error) = sqlx::query("BEGIN IMMEDIATE")
                .execute(&mut **connection)
                .await
            else {
                connection.transaction_started = Some(Instant::now());
                break;
            };
            let is_busy = error
                .as_database_error()
                .and_then(|error| error.code())
                .and_then(|code| code.parse::<i32>().ok())
                .is_some_and(|code| code & SQLITE_PRIMARY_RESULT_CODE_MASK == SQLITE_BUSY);
            if !is_busy {
                return Err(ClientStorageError::database(error));
            }

            // A busy BEGIN did not start a transaction. Retrying here cannot
            // repeat a write, and cancellation during the delay needs no rollback.
            connection.needs_rollback = false;
            let Some(delay) = retry_delays.next() else {
                return Err(ClientStorageError::WriteUnavailable(format!(
                    "BEGIN IMMEDIATE failed: {error}"
                )));
            };
            tokio::time::sleep(delay).await;
        }
        connection.memory_outbox_revision_before = if connection
            .memory_outbox_revision_tracking
            .load(Ordering::Acquire)
        {
            match sqlx::query_scalar(
                "SELECT revision FROM local_memory_outbox_activity WHERE singleton = 1",
            )
            .fetch_one(&mut **connection)
            .await
            {
                Ok(revision) => Some(revision),
                Err(sqlx::Error::Database(error))
                    if error
                        .message()
                        .contains("no such table: local_memory_outbox_activity") =>
                {
                    None
                }
                Err(error) => return Err(ClientStorageError::database(error)),
            }
        } else {
            None
        };
        Ok(())
    }

    pub(crate) async fn finish_write<T>(
        connection: &mut WriteConnection,
        result: Result<T, ClientStorageError>,
    ) -> Result<T, ClientStorageError> {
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
                #[cfg(all(test, unix))]
                super::migration_crash_tests::install_commit_checkpoint(
                    &mut *completion.connection,
                    "business_commit_inside",
                )
                .await;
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
                        #[cfg(all(test, unix))]
                        super::migration_crash_tests::checkpoint("business_commit_returned").await;
                        return Ok(value);
                    }
                    Err(error) => error,
                }
            }
            Err(error) => error,
        };
        // A failed COMMIT (e.g. deferred foreign keys) can leave the entire
        // transaction open. Preserve the original error, not a cleanup error.
        completion.clean = sqlx::query("ROLLBACK")
            .execute(&mut **completion.connection)
            .await
            .is_ok();
        Err(error)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transaction_tests::{assert_handle_and_version, file_storage};
    use std::{
        sync::{
            atomic::{AtomicBool, Ordering},
            mpsc, Arc,
        },
        time::Duration,
    };

    #[tokio::test]
    async fn unpolled_cleanup_future_retires_instead_of_recycling_dirty_handle() {
        let (_directory, storage) = file_storage().await;
        let mut connection = storage.acquire_write().await.unwrap();
        SqliteClientStorage::begin_immediate(&mut connection)
            .await
            .unwrap();
        sqlx::query("UPDATE local_agent_runs SET version = 2")
            .execute(&mut *connection)
            .await
            .unwrap();
        let pending = PendingRollback {
            connection: connection.connection.take(),
            runtime: connection.runtime.clone(),
            clean: false,
        };
        // No poll at all: even the cleanup function's first line cannot run.
        drop(pending.run());
        drop(connection);
        assert_handle_and_version(&storage, false, 1).await;
        storage.pool.close().await;
    }

    #[tokio::test]
    async fn cancelled_background_cleanup_retires_dirty_handle() {
        let (_directory, storage) = file_storage().await;
        let mut connection = storage.acquire_write().await.unwrap();
        SqliteClientStorage::begin_immediate(&mut connection)
            .await
            .unwrap();
        sqlx::query("UPDATE local_agent_runs SET version = 2")
            .execute(&mut *connection)
            .await
            .unwrap();
        let reached = Arc::new(AtomicBool::new(false));
        let callback_flag = reached.clone();
        let (release, resume) = mpsc::channel();
        let mut stopped = false;
        connection
            .lock_handle()
            .await
            .unwrap()
            .set_progress_handler(1, move || {
                if !stopped {
                    stopped = true;
                    callback_flag.store(true, Ordering::Release);
                    return resume.recv_timeout(Duration::from_secs(10)).is_ok();
                }
                true
            });
        let pending = PendingRollback {
            connection: connection.connection.take(),
            runtime: connection.runtime.clone(),
            clean: false,
        };
        let task = tokio::spawn(pending.run());
        tokio::time::timeout(Duration::from_secs(10), async {
            while !reached.load(Ordering::Acquire) {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        })
        .await
        .unwrap();
        assert!(
            storage.pool.try_acquire().is_none(),
            "cleanup still owns the pool permit"
        );
        task.abort();
        assert!(tokio::time::timeout(Duration::from_secs(10), task)
            .await
            .unwrap()
            .unwrap_err()
            .is_cancelled());
        release.send(()).unwrap();
        drop(connection);
        assert_handle_and_version(&storage, false, 1).await;
        storage.pool.close().await;
    }
}
