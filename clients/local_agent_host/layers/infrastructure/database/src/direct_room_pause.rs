// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_ports::DirectRoomPauseStore;

async fn state(
    connection: &mut PgConnection,
    owner: &str,
    room: &str,
) -> Result<(bool, bool), ClientStorageError> {
    sqlx::query_as(
        "SELECT EXISTS(SELECT 1 FROM local_agent_direct_room_pauses \
            WHERE owner_user_id = $1 AND room_id = $2), \
            EXISTS(SELECT 1 FROM local_agent_runs r \
                JOIN local_tasks t ON r.owner_entity_type = 'task' AND r.owner_entity_id = t.task_id \
                JOIN local_task_graphs g ON g.graph_id = t.graph_id \
                WHERE r.owner_user_id = $1 AND g.owner_user_id = $1 \
                  AND g.source_entity_type = 'agent_direct_message' \
                  AND payload_field(t.input_json, '$.agent_direct_room_id') = $2 \
                  AND (r.status = 'model_running' OR EXISTS (SELECT 1 FROM local_agent_tool_invocations i \
                      WHERE i.run_id = r.run_id AND i.status = 'running')))",
    )
    .bind(owner)
    .bind(room)
    .fetch_one(connection)
    .await
    .db()
}

#[async_trait]
impl DirectRoomPauseStore for PostgresClientStorage {
    async fn direct_room_pause(
        &self,
        command: &IdempotentCommand,
        owner: &str,
        room: &str,
        paused: Option<bool>,
        now: i64,
    ) -> Result<(bool, bool), ClientStorageError> {
        let Some(paused) = paused else {
            let mut connection = self.pool.acquire().await.db()?;
            return state(&mut connection, owner, room).await;
        };
        // Use the claim transaction lock. Once this commits, every prior claim is
        // visible to the drain check and later claims see the admission barrier.
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await?;
        let result = async {
            if let Some(replay) = Self::replay(&mut connection, command).await? {
                return Ok(replay);
            }
            let query = if paused {
                // A new pause after a partial resume must close all previous
                // exceptions and invalidate edits prepared against that generation.
                sqlx::query("DELETE FROM local_direct_releases WHERE owner_user_id=$1 AND room_id=$2")
                    .bind(owner).bind(room).execute(&mut *connection).await.db()?;
                sqlx::query("INSERT INTO local_agent_direct_room_pauses(owner_user_id, room_id) VALUES ($1, $2)
                    ON CONFLICT(owner_user_id,room_id) DO UPDATE SET generation=DEFAULT")
            } else {
                sqlx::query("DELETE FROM local_agent_direct_room_pauses WHERE owner_user_id = $1 AND room_id = $2")
            };
            query.bind(owner).bind(room).execute(&mut *connection).await.db()?;
            let result = state(&mut connection, owner, room).await?;
            Self::record_receipt(&mut connection, command, &result, now).await?;
            Ok(result)
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }
}
