// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[async_trait]
impl LocalAgentRunStore for PostgresClientStorage {
    async fn register_model_dispatch(
        &self,
        claim: &LocalAgentRunClaim,
        attempt_limit: u32,
        now: i64,
    ) -> Result<bool, ClientStorageError> {
        super::model_step_store::register_dispatch(self, claim, attempt_limit, now).await
    }

    async fn save_model_step(
        &self,
        claim: &LocalAgentRunClaim,
        step: &Value,
        now: i64,
    ) -> Result<(), ClientStorageError> {
        super::model_step_store::save(self, claim, step, now).await
    }

    async fn load_model_step(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<Option<Value>, ClientStorageError> {
        super::model_step_store::load(self, claim).await
    }

    async fn model_attempt_limit(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<Option<u32>, ClientStorageError> {
        sqlx::query_scalar::<_, i64>(
            "SELECT attempt_limit FROM local_agent_model_steps WHERE run_id = $1 AND run_version = $2",
        )
        .bind(&claim.run.run_id)
        .bind(claim.run.version as i64)
        .fetch_optional(&self.pool)
        .await
        .db()?.map(|limit|u32::try_from(limit).map_err(ClientStorageError::database)).transpose()
    }

    async fn has_run_event(
        &self,
        run_id: &str,
        event_id: &str,
    ) -> Result<bool, ClientStorageError> {
        sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM local_agent_events WHERE run_id = $1 AND event_id = $2)",
        )
        .bind(run_id)
        .bind(event_id)
        .fetch_one(&self.pool)
        .await
        .db()
    }

    async fn record_model_transport_phase(
        &self,
        claim: &chatos_local_agent_ports::ModelTransportClaim,
        event_id: &str,
        payload: &Value,
        observed_at_unix_ms: i64,
    ) -> Result<(), ClientStorageError> {
        let mut connection = self.acquire_write().await.db()?;
        // The process projection exposes only the phase and Run version.
        let compaction = matches!(
            payload["phase"].as_str(),
            Some(
                "compaction_started"
                    | "compaction_progress"
                    | "compaction_received"
                    | "compaction_skipped"
            )
        );
        let event_type = if payload.get("diagnostic").is_some() && !compaction {
            "model_step_diagnostic"
        } else {
            "model_transport_phase"
        };
        sqlx::query(
            "INSERT INTO local_agent_events(event_id, run_id, event_type, payload_json, created_at_unix_ms) \
             SELECT $1, run_id, $2, $3, $4 FROM local_agent_runs \
             WHERE run_id = $5 AND owner_user_id = $6 AND status = 'model_running' \
               AND claim_token = $7 AND version = $8 AND claim_until_unix_ms > $9",
        )
        .bind(event_id)
        .bind(event_type)
        .bind(serde_json::to_string(payload)?)
        .bind(observed_at_unix_ms)
        .bind(&claim.run_id)
        .bind(&claim.owner_user_id)
        .bind(&claim.claim_token)
        .bind(claim.run_version as i64)
        .bind(observed_at_unix_ms)
        .execute(&mut *connection)
        .await
        .map_err(|error| self.health.write_error(error))?;
        Ok(())
    }

    async fn create_run(
        &self,
        command: &IdempotentCommand,
        run: &LocalAgentRunRecord,
        event_id: &str,
    ) -> Result<LocalAgentRunRecord, ClientStorageError> {
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await.db()?;
        let result = async {
            if let Some(replay) = Self::replay(&mut connection, command).await.db()? {
                return Ok(replay);
            }
            Self::insert_run_on(&mut connection, run).await?;
            Self::insert_event(
                &mut connection,
                event_id,
                &run.run_id,
                "run_created",
                &serde_json::json!({"profile_key": run.profile_key}),
                run.created_at_unix_ms,
            )
            .await
            .db()?;
            Self::record_receipt(&mut connection, command, run, run.created_at_unix_ms)
                .await
                .db()?;
            Ok(run.clone())
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }

    async fn get_run(
        &self,
        run_id: &str,
    ) -> Result<Option<LocalAgentRunRecord>, ClientStorageError> {
        let mut connection = self.pool.acquire().await.db()?;
        let mut run = Self::fetch_run_on(&mut connection, run_id).await?;
        if let Some(run) = run.as_mut() {
            super::task_followup_gate::attach_context(&mut connection, run).await?;
        }
        Ok(run)
    }

    async fn get_run_for_owner(
        &self,
        owner_user_id: &str,
        run_id: &str,
    ) -> Result<Option<LocalAgentRunRecord>, ClientStorageError> {
        run_owner_store::get_run(self, owner_user_id, run_id).await
    }

    async fn list_runs(
        &self,
        owner_user_id: &str,
        scope: LocalAgentRunListScope,
        status: Option<LocalAgentRunStatus>,
        updated_after_unix_ms: Option<i64>,
        before_updated_at_unix_ms: Option<i64>,
        before_run_id: Option<&str>,
        limit: u32,
    ) -> Result<LocalAgentRunPage, ClientStorageError> {
        run_query_store::list_runs(
            self,
            owner_user_id,
            scope,
            status,
            updated_after_unix_ms,
            before_updated_at_unix_ms,
            before_run_id,
            limit,
        )
        .await
    }

    async fn recover_expired_claims(
        &self,
        owner_user_id: &str,
        now_unix_ms: i64,
    ) -> Result<u64, ClientStorageError> {
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await.db()?;
        let result =
            run_recovery_store::recover_expired_claims(&mut connection, owner_user_id, now_unix_ms)
                .await;
        Self::finish_write(&mut connection, result).await
    }

    async fn renew_run_claim(
        &self,
        owner_user_id: &str,
        run_id: &str,
        claim_token: &str,
        expected_version: u64,
        now_unix_ms: i64,
        claim_until_unix_ms: i64,
    ) -> Result<bool, ClientStorageError> {
        run_owner_store::renew_claim(
            self,
            owner_user_id,
            run_id,
            claim_token,
            expected_version,
            now_unix_ms,
            claim_until_unix_ms,
        )
        .await
    }

    async fn claim_next_run(
        &self,
        command: &IdempotentCommand,
        owner_user_id: &str,
        worker_id: &str,
        claim_token: &str,
        now_unix_ms: i64,
        claim_until_unix_ms: i64,
        event_id: &str,
    ) -> Result<Option<LocalAgentRunClaim>, ClientStorageError> {
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await.db()?;
        let result = async {
            if let Some(replay) = Self::replay(&mut connection, command).await.db()? {
                return Ok(replay);
            }
            run_recovery_store::recover_model_leases(&mut connection, owner_user_id, now_unix_ms)
                .await
                .db()?;
            let candidate = sqlx::query(
                "SELECT run_id, status, version, \
                   CASE WHEN status = 'retry_scheduled' THEN (\
                     SELECT CASE WHEN payload_field(e.payload_json, '$.scheduled_run_version')::bigint = local_agent_runs.version \
                                 THEN payload_field(e.payload_json, '$.memory_context_deadline_unix_ms')::bigint END \
                     FROM local_agent_events e \
                     WHERE e.run_id = local_agent_runs.run_id AND e.event_type = 'retry_scheduled' \
                     ORDER BY e.cursor DESC LIMIT 1\
                   ) WHEN status IN ('model_ready', 'continuation_ready') THEN (\
                     SELECT CASE WHEN payload_field(e.payload_json, '$.requeued_run_version')::bigint = local_agent_runs.version \
                                 THEN payload_field(e.payload_json, '$.memory_context_deadline_unix_ms')::bigint END \
                     FROM local_agent_events e \
                     WHERE e.run_id = local_agent_runs.run_id AND e.event_type = 'claim_expired_requeued' \
                     ORDER BY e.cursor DESC LIMIT 1\
                   ) END AS memory_context_deadline_unix_ms, \
                   payload_field(input_json, '$.task_graph_recovery.type') AS recovery_type, \
                   (SELECT recovery_turn.status FROM local_conversation_turns recovery_turn \
                     WHERE recovery_turn.run_id = local_agent_runs.run_id \
                       AND NOT EXISTS (SELECT 1 FROM local_conversation_turns newer_turn \
                         WHERE newer_turn.conversation_id = recovery_turn.conversation_id \
                           AND (newer_turn.created_at_unix_ms > recovery_turn.created_at_unix_ms \
                             OR (newer_turn.created_at_unix_ms = recovery_turn.created_at_unix_ms \
                               AND newer_turn.insertion_order > recovery_turn.insertion_order))) \
                     LIMIT 1) AS recovery_turn_status \
                 FROM local_agent_runs \
                 WHERE owner_user_id = $1 AND iteration < max_iterations \
                    AND status IN ('queued', 'model_ready', 'continuation_ready', 'retry_scheduled') \
                    AND (status <> 'retry_scheduled' OR next_attempt_at_unix_ms <= $2) \
                    AND NOT EXISTS (SELECT 1 FROM local_agent_held_tasks f \
                   WHERE local_agent_runs.owner_entity_type = 'task' \
                     AND f.task_id = local_agent_runs.owner_entity_id) \
                 AND (payload_field(input_json, '$.task_graph_recovery.type') IS NULL OR EXISTS (\
                   SELECT 1 FROM local_conversation_turns recovery_turn \
                   WHERE recovery_turn.run_id = local_agent_runs.run_id \
                     AND recovery_turn.status IN ('running','succeeded','failed') \
                     AND NOT EXISTS (SELECT 1 FROM local_conversation_turns newer_turn \
                       WHERE newer_turn.conversation_id = recovery_turn.conversation_id \
                         AND (newer_turn.created_at_unix_ms > recovery_turn.created_at_unix_ms \
                           OR (newer_turn.created_at_unix_ms = recovery_turn.created_at_unix_ms \
                             AND newer_turn.insertion_order > recovery_turn.insertion_order)))\
                 )) \
                 ORDER BY created_at_unix_ms, run_id LIMIT 1",
            )
            .bind(owner_user_id)
            .bind(now_unix_ms)
            .fetch_optional(&mut *connection)
            .await
            .db()?;
            let Some(candidate) = candidate else {
                return Ok(None);
            };
            let run_id: String = candidate.try_get("run_id").db()?;
            let candidate_status: String = candidate.try_get("status").db()?;
            let previous_version: i64 = candidate.try_get("version").db()?;
            let memory_context_deadline_unix_ms =
                candidate.try_get("memory_context_deadline_unix_ms").db()?;
            let recovery_type: Option<String> = candidate.try_get("recovery_type").db()?;
            let recovery_turn_status: Option<String> =
                candidate.try_get("recovery_turn_status").db()?;
            if recovery_type.as_deref() == Some("task_graph_recovery")
                && recovery_turn_status.as_deref() != Some("running")
            {
                let reopened = sqlx::query(
                    "UPDATE local_conversation_turns SET status = 'running', updated_at_unix_ms = $1 \
                     WHERE run_id = $2 AND status IN ('succeeded','failed') \
                       AND NOT EXISTS (SELECT 1 FROM local_conversation_turns newer_turn \
                         WHERE newer_turn.conversation_id = local_conversation_turns.conversation_id \
                           AND (newer_turn.created_at_unix_ms > local_conversation_turns.created_at_unix_ms \
                             OR (newer_turn.created_at_unix_ms = local_conversation_turns.created_at_unix_ms \
                               AND newer_turn.insertion_order > local_conversation_turns.insertion_order)))",
                )
                .bind(now_unix_ms)
                .bind(&run_id)
                .execute(&mut *connection)
                .await
                .db()?;
                if reopened.rows_affected() != 1 {
                    return Err(ClientStorageError::Conflict(format!(
                        "Task Graph recovery changed while claiming: {run_id}"
                    )));
                }
                sqlx::query(
                    "UPDATE local_conversations SET version = version + 1, updated_at_unix_ms = $1 \
                     WHERE conversation_id = (SELECT conversation_id \
                       FROM local_conversation_turns WHERE run_id = $2)",
                )
                .bind(now_unix_ms)
                .bind(&run_id)
                .execute(&mut *connection)
                .await
                .db()?;
            }
            super::model_step_store::advance(&mut connection, &run_id, previous_version, false)
                .await?;
            let updated = sqlx::query(
                "UPDATE local_agent_runs SET status = 'model_running', iteration = iteration + 1, \
                 version = version + 1, claim_token = $1, claim_until_unix_ms = $2, \
                 next_attempt_at_unix_ms = NULL, \
                 terminal_outcome_json = CASE \
                   WHEN payload_field(input_json, '$.task_graph_recovery.type') = 'task_graph_recovery' \
                   THEN NULL ELSE terminal_outcome_json END, \
                 updated_at_unix_ms = $3 WHERE run_id = $4",
            )
            .bind(claim_token)
            .bind(claim_until_unix_ms)
            .bind(now_unix_ms)
            .bind(&run_id)
            .execute(&mut *connection)
            .await
            .db()?;
            if updated.rows_affected() != 1 {
                return Err(ClientStorageError::Conflict(format!(
                    "run changed while claiming: {run_id}"
                )));
            }
            let claimed = Self::fetch_run_on(&mut connection, &run_id)
                .await?
                .ok_or_else(|| ClientStorageError::NotFound(run_id.clone()))?;
            let claimed_version = claimed.version;
            if conversation_guidance::attach_pending_guidance_to_claim(
                &mut connection,
                &run_id,
                claimed_version,
                claimed.owner_entity_type == "task",
                now_unix_ms,
            )
            .await?
            {
                sqlx::query("DELETE FROM local_agent_model_steps WHERE run_id = $1 AND run_version = $2")
                    .bind(&run_id)
                    .bind(claimed_version as i64)
                    .execute(&mut *connection)
                    .await
                    .db()?;
            }
            let model_response_saved = super::model_step_store::has_response(
                &mut connection, &run_id, claimed_version,
            ).await?;
            Self::insert_event(
                &mut connection,
                event_id,
                &run_id,
                "run_claimed",
                &serde_json::json!({
                    "worker_id": worker_id,
                    "claim_until_unix_ms": claim_until_unix_ms,
                    "run_version": claimed_version,
                    "resume_saved_response": model_response_saved,
                    "memory_context_deadline_unix_ms": memory_context_deadline_unix_ms
                }),
                now_unix_ms,
            )
            .await
            .db()?;
            let mut run = Self::fetch_run_on(&mut connection, &run_id)
                .await
                .db()?
                .ok_or_else(|| ClientStorageError::NotFound(run_id.clone()))?;
            super::model_step_store::restore_memory(&mut connection, &run, claim_token).await?;
            super::run_continuation::bind_memory_records(&mut connection, &mut run).await?;
            super::task_guidance::restore_sources(&mut connection, &mut run).await?;
            super::task_followup_gate::attach_context(&mut connection, &mut run).await?;
            if candidate_status == "queued" && run.owner_entity_type == "task" {
                let task_started = sqlx::query(
                    "UPDATE local_tasks SET status = 'running', version = version + 1, \
                     updated_at_unix_ms = $1 WHERE task_id = $2 AND status = 'ready' \
                     AND active_run_id = $3",
                )
                .bind(now_unix_ms)
                .bind(&run.owner_entity_id)
                .bind(&run.run_id)
                .execute(&mut *connection)
                .await
                .db()?;
                if task_started.rows_affected() != 1 {
                    let task_exists: i64 =
                        sqlx::query_scalar("SELECT COUNT(*) FROM local_tasks WHERE task_id = $1")
                            .bind(&run.owner_entity_id)
                            .fetch_one(&mut *connection)
                            .await
                            .db()?;
                    if task_exists != 0 {
                        return Err(ClientStorageError::Conflict(format!(
                            "queued Task changed before model claim: {}",
                            run.owner_entity_id
                        )));
                    }
                }
                task_conversation_writeback::write_back_task_run_started(
                    &mut connection,
                    &run,
                    now_unix_ms,
                )
                .await?;
            }
            let response = Some(LocalAgentRunClaim {
                worker_id: worker_id.to_string(),
                claim_token: claim_token.to_string(),
                run,
                memory_context_deadline_unix_ms,
            });
            Self::record_receipt(&mut connection, command, &response, now_unix_ms)
                .await
                .db()?;
            Ok(response)
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }

    async fn next_retry_at(&self, owner_user_id: &str) -> Result<Option<i64>, ClientStorageError> {
        run_query_store::next_retry_at(self, owner_user_id).await
    }

    async fn ready_host_work_count(
        &self,
        owner_user_id: &str,
        now_unix_ms: i64,
        include_tool_names: Option<&[String]>,
        exclude_tool_names: &[String],
        tool_execution_route: Option<chatos_local_agent_protocol::LocalAgentToolExecutionRoute>,
    ) -> Result<u64, ClientStorageError> {
        run_query_store::ready_host_work_count(
            self,
            owner_user_id,
            now_unix_ms,
            include_tool_names,
            exclude_tool_names,
            tool_execution_route,
        )
        .await
    }

    async fn apply_transition(
        &self,
        command: &IdempotentCommand,
        transition: &RunTransition,
    ) -> Result<LocalAgentRunRecord, ClientStorageError> {
        let started = std::time::Instant::now();
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await.db()?;
        let result = async {
            if let Some(replay) = Self::replay(&mut connection, command).await.db()? {
                return Ok(replay);
            }
            super::memory_outbox_store::publish_step_records(
                &mut connection,
                &transition.run_id,
                &transition.claim_token,
                transition.expected_version,
                transition.occurred_at_unix_ms,
            )
            .await?;
            // A retry repeats the same logical iteration.
            let refund_model_iteration = transition.next_status == LocalAgentRunStatus::RetryScheduled;
            if transition.next_status == LocalAgentRunStatus::RetryScheduled {
                super::model_step_store::advance(
                    &mut connection,
                    &transition.run_id,
                    transition.expected_version as i64,
                    true,
                )
                .await?;
            }
            let updated = sqlx::query(
                "UPDATE local_agent_runs SET status = $1, model_attempt = $2, iteration = iteration - $3, version = version + 1, \
                 claim_token = NULL, claim_until_unix_ms = NULL, next_attempt_at_unix_ms = $4, \
                 pending_tool_batch_json = $5, terminal_outcome_json = $6, \
                 checkpoint_json = COALESCE($7, checkpoint_json), \
                 continuation_input_json = CASE WHEN $8 THEN NULL ELSE continuation_input_json END, \
                 updated_at_unix_ms = $9 \
                 WHERE run_id = $10 AND status = $11 AND version = $12 AND claim_token = $13 \
                 AND claim_until_unix_ms > $14",
            )
            .bind(transition.next_status.as_str())
            .bind(i64::from(transition.next_model_attempt))
            .bind(i64::from(refund_model_iteration))
            .bind(transition.next_attempt_at_unix_ms)
            .bind(json_option(&transition.pending_tool_batch)?)
            .bind(json_option(&transition.terminal_outcome)?)
            .bind(checkpoint_option(&transition.checkpoint)?)
            .bind(transition.clear_continuation_input)
            .bind(transition.occurred_at_unix_ms)
            .bind(&transition.run_id)
            .bind(transition.expected_status.as_str())
            .bind(transition.expected_version as i64)
            .bind(&transition.claim_token)
            .bind(transition.occurred_at_unix_ms.saturating_add(started.elapsed().as_millis() as i64))
            .execute(&mut *connection)
            .await.db()?;
            if updated.rows_affected() != 1 {
                return Err(ClientStorageError::Conflict(format!(
                    "run claim or version changed: {}",
                    transition.run_id
                )));
            }
            Self::insert_event(
                &mut connection,
                &transition.event_id,
                &transition.run_id,
                &transition.event_type,
                &transition.event_payload,
                transition.occurred_at_unix_ms,
            )
            .await
            .db()?;
            if let Some(batch) = transition.tool_batch.as_ref() {
                tool_store::insert_tool_batch(
                    &mut connection,
                    &transition.run_id,
                    batch,
                    transition.occurred_at_unix_ms,
                )
                .await
                .db()?;
            }
            let run = Self::fetch_run_on(&mut connection, &transition.run_id)
                .await
                .db()?
                .ok_or_else(|| ClientStorageError::NotFound(transition.run_id.clone()))?;
            task_lifecycle::reconcile_task_after_run(
                &mut connection,
                &run,
                transition.occurred_at_unix_ms,
            )
            .await
            .db()?;
            task_conversation_writeback::write_back_terminal_task_run(
                &mut connection,
                &run,
                transition.occurred_at_unix_ms,
            )
            .await?;
            conversation_lifecycle::reconcile_conversation_after_run(
                &mut connection,
                &run,
                transition.occurred_at_unix_ms,
            )
            .await?;
            let run = run_recovery_store::recover_transition(
                &mut connection,
                run,
                transition.occurred_at_unix_ms,
            )
            .await?;
            super::requirement_plan_store::link_survey_evidence_for_saved_plan(
                &mut connection,
                &run,
                transition.occurred_at_unix_ms,
            )
            .await?;
            Self::record_receipt(
                &mut connection,
                command,
                &run,
                transition.occurred_at_unix_ms,
            )
            .await
            .db()?;
            Ok(run)
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }

    async fn resume_run(
        &self,
        command: &IdempotentCommand,
        run_id: &str,
        expected_version: u64,
        expected_status: LocalAgentRunStatus,
        continuation_input: &Value,
        event_id: &str,
        now_unix_ms: i64,
    ) -> Result<LocalAgentRunRecord, ClientStorageError> {
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await.db()?;
        let result = async {
            if let Some(replay) = Self::replay(&mut connection, command).await.db()? {
                return Ok(replay);
            }
            let current = Self::fetch_run_on(&mut connection, run_id)
                .await
                .db()?
                .ok_or_else(|| ClientStorageError::NotFound(run_id.to_string()))?;
            if expected_status == LocalAgentRunStatus::WaitingUser {
                requirement_survey_store::reject_resume_with_open_survey(&mut connection, run_id)
                    .await?;
            }
            let requested = continuation_input;
            let continuation_input =
                super::run_continuation::for_resume(&mut connection, &current, continuation_input)
                    .await?;
            let updated = sqlx::query(
                "UPDATE local_agent_runs SET status = 'continuation_ready', \
                 version = version + 1, continuation_input_json = $1, updated_at_unix_ms = $2 \
                 WHERE run_id = $3 AND status = $4 AND version = $5",
            )
            .bind(serde_json::to_string(&continuation_input)?)
            .bind(now_unix_ms)
            .bind(run_id)
            .bind(expected_status.as_str())
            .bind(expected_version as i64)
            .execute(&mut *connection)
            .await
            .db()?;
            if updated.rows_affected() != 1 {
                return Err(ClientStorageError::Conflict(format!(
                    "run status or version changed while resuming: {run_id}"
                )));
            }
            super::project_history_write::write_reply_on_resume(
                &mut connection,
                &current,
                requested,
                now_unix_ms,
            )
            .await?;
            Self::insert_event(
                &mut connection,
                event_id,
                run_id,
                "run_resumed",
                &continuation_input,
                now_unix_ms,
            )
            .await
            .db()?;
            let run = Self::fetch_run_on(&mut connection, run_id)
                .await
                .db()?
                .ok_or_else(|| ClientStorageError::NotFound(run_id.to_string()))?;
            Self::record_receipt(&mut connection, command, &run, now_unix_ms)
                .await
                .db()?;
            Ok(run)
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }

    async fn resume_run_for_owner(
        &self,
        command: &IdempotentCommand,
        owner_user_id: &str,
        run_id: &str,
        expected_version: u64,
        expected_status: LocalAgentRunStatus,
        continuation_input: &Value,
        event_id: &str,
        now_unix_ms: i64,
    ) -> Result<LocalAgentRunRecord, ClientStorageError> {
        run_owner_store::resume_run(
            self,
            command,
            owner_user_id,
            run_id,
            expected_version,
            expected_status,
            continuation_input,
            event_id,
            now_unix_ms,
        )
        .await
    }

    async fn cancel_run(
        &self,
        command: &IdempotentCommand,
        run_id: &str,
        expected_version: Option<u64>,
        reason: &str,
        event_id: &str,
        now_unix_ms: i64,
    ) -> Result<LocalAgentRunRecord, ClientStorageError> {
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await.db()?;
        let result = async {
            if let Some(replay) = Self::replay(&mut connection, command).await.db()? {
                return Ok(replay);
            }
            let run = run_commands::cancel_run_on(
                &mut connection,
                run_id,
                expected_version,
                reason,
                event_id,
                now_unix_ms,
            )
            .await?;
            Self::record_receipt(&mut connection, command, &run, now_unix_ms)
                .await
                .db()?;
            Ok(run)
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }

    async fn cancel_run_for_owner(
        &self,
        command: &IdempotentCommand,
        owner_user_id: &str,
        run_id: &str,
        expected_version: Option<u64>,
        reason: &str,
        event_id: &str,
        now_unix_ms: i64,
    ) -> Result<LocalAgentRunRecord, ClientStorageError> {
        run_owner_store::cancel_run(
            self,
            command,
            owner_user_id,
            run_id,
            expected_version,
            reason,
            event_id,
            now_unix_ms,
        )
        .await
    }

    async fn list_events(
        &self,
        after_cursor: i64,
        limit: u32,
        run_id: Option<&str>,
    ) -> Result<Vec<LocalAgentEventRecord>, ClientStorageError> {
        run_owner_store::list_events_unscoped(self, after_cursor, limit, run_id).await
    }

    async fn list_events_for_owner(
        &self,
        owner_user_id: &str,
        after_cursor: i64,
        limit: u32,
        run_id: Option<&str>,
        event_type: Option<&str>,
        newest_first: bool,
        payload_mode: chatos_local_agent_protocol::LocalAgentEventPayloadMode,
    ) -> Result<Vec<LocalAgentEventRecord>, ClientStorageError> {
        run_owner_store::list_events(
            self,
            owner_user_id,
            after_cursor,
            limit,
            run_id,
            event_type,
            newest_first,
            payload_mode,
        )
        .await
    }

    async fn latest_event_cursor_for_owner(
        &self,
        owner_user_id: &str,
    ) -> Result<i64, ClientStorageError> {
        run_owner_store::latest_event_cursor(self, owner_user_id).await
    }

    async fn health_check(&self) -> Result<(), ClientStorageError> {
        self.health.check()?;
        maintenance::verify_available(&self.pool).await
    }
}
