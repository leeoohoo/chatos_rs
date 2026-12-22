// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{
    ClientStorageError, IdempotentCommand, LocalCapabilityPolicySnapshot,
    LocalCapabilitySnapshotStore, PgResultExt, PostgresClientStorage,
};
use async_trait::async_trait;
use sqlx::Row;

const SNAPSHOT_SELECT: &str =
    "SELECT owner_user_id, profile_key, capability_policy_revision, instructions, \
     prefixed_input_items_json, tools_json FROM local_capability_policy_snapshots \
     WHERE owner_user_id = $1 AND profile_key = $2 AND capability_policy_revision = $3";

#[async_trait]
impl LocalCapabilitySnapshotStore for PostgresClientStorage {
    async fn put_capability_snapshot(
        &self,
        command: &IdempotentCommand,
        snapshot: &LocalCapabilityPolicySnapshot,
        now_unix_ms: i64,
    ) -> Result<LocalCapabilityPolicySnapshot, ClientStorageError> {
        snapshot
            .validate()
            .map_err(ClientStorageError::InvalidState)?;
        if now_unix_ms < 0 {
            return Err(ClientStorageError::InvalidState(
                "capability snapshot timestamp must not be negative".to_string(),
            ));
        }
        let mut connection = self.acquire_write().await.db()?;
        if let Some(replay) = Self::replay(&mut connection, command).await? {
            return Ok(replay);
        }
        if let Some(current) = fetch_snapshot(
            &mut connection,
            &snapshot.owner_user_id,
            &snapshot.profile_key,
            &snapshot.capability_policy_revision,
        )
        .await?
        {
            if current == *snapshot {
                return Ok(current);
            }
            return Err(ClientStorageError::Conflict(format!(
                "capability revision already contains different content: {}@{}",
                snapshot.profile_key, snapshot.capability_policy_revision
            )));
        }
        Self::begin_write(&mut connection).await?;
        let result = async {
            if let Some(replay) = Self::replay(&mut connection, command).await? {
                return Ok(replay);
            }
            if let Some(current) = fetch_snapshot(
                &mut connection,
                &snapshot.owner_user_id,
                &snapshot.profile_key,
                &snapshot.capability_policy_revision,
            )
            .await?
            {
                if current == *snapshot {
                    return Ok(current);
                }
                return Err(ClientStorageError::Conflict(format!(
                    "capability revision already contains different content: {}@{}",
                    snapshot.profile_key, snapshot.capability_policy_revision
                )));
            }
            sqlx::query(
                "INSERT INTO local_capability_policy_snapshots(\
                 owner_user_id, profile_key, capability_policy_revision, instructions, \
                 prefixed_input_items_json, tools_json, created_at_unix_ms) \
                 VALUES($1, $2, $3, $4, $5, $6, $7)",
            )
            .bind(&snapshot.owner_user_id)
            .bind(&snapshot.profile_key)
            .bind(&snapshot.capability_policy_revision)
            .bind(&snapshot.instructions)
            .bind(serde_json::to_string(&snapshot.prefixed_input_items)?)
            .bind(serde_json::to_string(&snapshot.tools)?)
            .bind(now_unix_ms)
            .execute(&mut *connection)
            .await
            .db()?;
            Self::record_receipt(&mut connection, command, snapshot, now_unix_ms).await?;
            Ok(snapshot.clone())
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }

    async fn get_capability_snapshot(
        &self,
        owner_user_id: &str,
        profile_key: &str,
        capability_policy_revision: &str,
    ) -> Result<Option<LocalCapabilityPolicySnapshot>, ClientStorageError> {
        let mut connection = self.pool.acquire().await.db()?;
        fetch_snapshot(
            &mut connection,
            owner_user_id,
            profile_key,
            capability_policy_revision,
        )
        .await
    }

    async fn get_latest_capability_snapshot(
        &self,
        owner_user_id: &str,
        profile_key: &str,
    ) -> Result<Option<LocalCapabilityPolicySnapshot>, ClientStorageError> {
        let mut connection = self.pool.acquire().await.db()?;
        let row = sqlx::query(
            "SELECT owner_user_id, profile_key, capability_policy_revision, instructions, \
             prefixed_input_items_json, tools_json FROM local_capability_policy_snapshots \
             WHERE owner_user_id = $1 AND profile_key = $2 \
             ORDER BY created_at_unix_ms DESC, insertion_order DESC LIMIT 1",
        )
        .bind(owner_user_id)
        .bind(profile_key)
        .fetch_optional(&mut *connection)
        .await
        .db()?;
        row.map(|row| decode_snapshot(&row)).transpose()
    }
}

async fn fetch_snapshot(
    connection: &mut sqlx::PgConnection,
    owner_user_id: &str,
    profile_key: &str,
    capability_policy_revision: &str,
) -> Result<Option<LocalCapabilityPolicySnapshot>, ClientStorageError> {
    let row = sqlx::query(SNAPSHOT_SELECT)
        .bind(owner_user_id)
        .bind(profile_key)
        .bind(capability_policy_revision)
        .fetch_optional(&mut *connection)
        .await
        .db()?;
    row.map(|row| decode_snapshot(&row)).transpose()
}

fn decode_snapshot(
    row: &sqlx::postgres::PgRow,
) -> Result<LocalCapabilityPolicySnapshot, ClientStorageError> {
    let prefixed_input_items: String = row.try_get("prefixed_input_items_json").db()?;
    let tools: String = row.try_get("tools_json").db()?;
    let snapshot = LocalCapabilityPolicySnapshot {
        owner_user_id: row.try_get("owner_user_id").db()?,
        profile_key: row.try_get("profile_key").db()?,
        capability_policy_revision: row.try_get("capability_policy_revision").db()?,
        instructions: row.try_get("instructions").db()?,
        prefixed_input_items: serde_json::from_str(&prefixed_input_items)?,
        tools: serde_json::from_str(&tools)?,
    };
    snapshot
        .validate()
        .map_err(ClientStorageError::InvalidState)?;
    Ok(snapshot)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn command(id: &str, fingerprint: &str) -> IdempotentCommand {
        IdempotentCommand {
            command_id: id.to_string(),
            request_fingerprint: fingerprint.to_string(),
            persist_receipt: true,
        }
    }

    fn snapshot(owner_user_id: &str, instructions: &str) -> LocalCapabilityPolicySnapshot {
        LocalCapabilityPolicySnapshot {
            owner_user_id: owner_user_id.to_string(),
            profile_key: "main_chat".to_string(),
            capability_policy_revision: "policy-1".to_string(),
            instructions: Some(instructions.to_string()),
            prefixed_input_items: vec![serde_json::json!({"role": "developer"})],
            tools: vec![serde_json::json!({"name": "read_file"})],
        }
    }

    #[tokio::test]
    async fn identical_capability_revisions_are_isolated_by_owner() {
        let storage = PostgresClientStorage::connect_isolated()
            .await
            .expect("storage");
        storage
            .put_capability_snapshot(
                &command("put-owner-1", "policy-a"),
                &snapshot("user-1", "policy a"),
                1_000,
            )
            .await
            .expect("put first owner");
        storage
            .put_capability_snapshot(
                &command("put-owner-2", "policy-b"),
                &snapshot("user-2", "policy b"),
                2_000,
            )
            .await
            .expect("put second owner");

        let first = storage
            .get_capability_snapshot("user-1", "main_chat", "policy-1")
            .await
            .expect("get first owner")
            .expect("first snapshot");
        let second = storage
            .get_capability_snapshot("user-2", "main_chat", "policy-1")
            .await
            .expect("get second owner")
            .expect("second snapshot");
        assert_eq!(first.instructions.as_deref(), Some("policy a"));
        assert_eq!(second.instructions.as_deref(), Some("policy b"));
        assert!(storage
            .get_capability_snapshot("user-3", "main_chat", "policy-1")
            .await
            .expect("cross-owner read")
            .is_none());
    }

    #[tokio::test]
    async fn latest_capability_snapshot_is_isolated_by_owner_and_profile() {
        let storage = PostgresClientStorage::connect_isolated()
            .await
            .expect("storage");
        let first = snapshot("user-1", "old policy");
        storage
            .put_capability_snapshot(&command("put-old", "old"), &first, 1_000)
            .await
            .expect("put old policy");
        let mut latest = snapshot("user-1", "new policy");
        latest.capability_policy_revision = "policy-2".to_string();
        storage
            .put_capability_snapshot(&command("put-new", "new"), &latest, 2_000)
            .await
            .expect("put new policy");
        storage
            .put_capability_snapshot(
                &command("put-other-owner", "other-owner"),
                &snapshot("user-2", "other policy"),
                3_000,
            )
            .await
            .expect("put other owner policy");

        let restored = storage
            .get_latest_capability_snapshot("user-1", "main_chat")
            .await
            .expect("get latest policy")
            .expect("latest policy");
        assert_eq!(restored.capability_policy_revision, "policy-2");
        assert_eq!(restored.instructions.as_deref(), Some("new policy"));
        assert!(storage
            .get_latest_capability_snapshot("user-1", "task_execution")
            .await
            .expect("other profile lookup")
            .is_none());
        assert_eq!(
            storage
                .get_latest_capability_snapshot("user-2", "main_chat")
                .await
                .expect("other owner lookup")
                .expect("other owner policy")
                .instructions
                .as_deref(),
            Some("other policy")
        );
    }

    #[tokio::test]
    async fn immutable_snapshot_round_trips_and_rejects_revision_reuse() {
        let storage = PostgresClientStorage::connect_isolated()
            .await
            .expect("storage");
        storage
            .put_capability_snapshot(
                &command("put-1", "local"),
                &snapshot("user-1", "local policy"),
                1_000,
            )
            .await
            .expect("put snapshot");
        storage
            .put_capability_snapshot(
                &command("put-2", "local"),
                &snapshot("user-1", "local policy"),
                2_000,
            )
            .await
            .expect("idempotent put");
        let receipt_count: i64 =
            sqlx::query_scalar("SELECT COUNT(*) FROM local_agent_command_receipts")
                .fetch_one(&storage.pool)
                .await
                .expect("receipt count");
        assert_eq!(receipt_count, 1);
        assert_eq!(
            storage
                .get_capability_snapshot("user-1", "main_chat", "policy-1")
                .await
                .expect("get snapshot"),
            Some(snapshot("user-1", "local policy"))
        );
        let error = storage
            .put_capability_snapshot(
                &command("put-3", "different"),
                &snapshot("user-1", "different policy"),
                3_000,
            )
            .await
            .expect_err("revision reuse must fail");
        assert!(matches!(error, ClientStorageError::Conflict(_)));
    }

    #[tokio::test]
    async fn snapshot_survives_database_reopen() {
        let directory = tempfile::tempdir().unwrap();
        let database_path = directory.path().join("client.pgstore");
        let storage = PostgresClientStorage::connect_local(&database_path)
            .await
            .expect("storage");
        storage
            .put_capability_snapshot(
                &command("put-restart", "restart"),
                &snapshot("user-1", "restart policy"),
                1_000,
            )
            .await
            .expect("put snapshot");
        storage.pool.close().await;
        drop(storage);

        let reopened = PostgresClientStorage::connect_local(&database_path)
            .await
            .expect("reopen storage");
        assert_eq!(
            reopened
                .get_capability_snapshot("user-1", "main_chat", "policy-1")
                .await
                .expect("get snapshot"),
            Some(snapshot("user-1", "restart policy"))
        );
        reopened.pool.close().await;
        drop(reopened);
        assert!(!database_path.exists());
    }
}
