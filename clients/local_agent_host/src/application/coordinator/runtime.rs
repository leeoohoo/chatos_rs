impl LocalAgentHostCoordinator {
    // Retry failures of the outbox itself separately from individual
    // deliveries. No message bodies or database diagnostics enter health.
    async fn run_memory_until_shutdown(
        &self,
        mut shutdown: watch::Receiver<bool>,
    ) -> Result<(), LocalAgentCoordinatorError> {
        let mut delay = Duration::from_millis(100);
        loop {
            if *shutdown.borrow() {
                return Ok(());
            }
            let since = Instant::now();
            match self.run_memory_loop(shutdown.clone()).await {
                Ok(()) => return Ok(()),
                Err(LocalAgentCoordinatorError::MemorySync(_)) => {
                    self.record_memory_worker_error();
                }
                Err(error) => return Err(error),
            }
            if since.elapsed() >= Duration::from_secs(5) {
                delay = Duration::from_millis(100);
            }
            tokio::select! {
                _ = tokio::time::sleep(delay) => {}
                changed = shutdown.changed() => {
                    if changed.is_err() || *shutdown.borrow() { return Ok(()); }
                }
            }
            delay = (delay * 2).min(Duration::from_secs(5));
        }
    }

    fn record_memory_worker_error(&self) {
        let previous = self
            .memory_worker_errors
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        if previous == 0 || (previous + 1).is_power_of_two() {
            eprintln!(
                "Local memory outbox failed, retrying (failure count {})",
                previous + 1
            );
        }
    }

    async fn run_memory_loop(
        &self,
        mut shutdown: watch::Receiver<bool>,
    ) -> Result<(), LocalAgentCoordinatorError> {
        let Some(worker) = self.memory_sync_worker.as_ref() else {
            return Ok(());
        };
        let mut accepting_new_work = self.accepting_new_work.subscribe();
        let mut failure_backoff = Duration::ZERO;
        loop {
            if *shutdown.borrow() {
                return Ok(());
            }
            while !*accepting_new_work.borrow() {
                tokio::select! {
                    changed = accepting_new_work.changed() => {
                        if changed.is_err() {
                            return Ok(());
                        }
                    }
                    changed = shutdown.changed() => {
                        if changed.is_err() || *shutdown.borrow() {
                            return Ok(());
                        }
                    }
                }
            }
            let observed_revision = worker.outbox_revision();
            let tick = {
                let Some(_activity) = self.begin_admitted_work(&self.memory_work_activity).await
                else {
                    continue;
                };
                worker.run_once().await
            };
            match tick {
                Ok(MemorySyncTick::Synced { .. }) => {
                    self.signal_activity();
                    failure_backoff = Duration::ZERO;
                    continue;
                }
                Ok(MemorySyncTick::Idle) => {
                    failure_backoff = Duration::ZERO;
                }
                Ok(MemorySyncTick::RetryScheduled { .. }) | Err(_) => {
                    // A scheduled retry belongs to one record. Immediately try
                    // the next eligible row, throttling consecutive failures
                    // when the remote service is unavailable. Only Idle waits
                    // for a durable retry deadline or a new outbox revision.
                    if tick.is_err() {
                        self.record_memory_worker_error();
                    }
                    if tick.is_ok() {
                        self.signal_activity();
                        if failure_backoff.is_zero() {
                            failure_backoff = Duration::from_millis(100);
                            continue;
                        }
                    }
                    failure_backoff = failure_backoff.max(Duration::from_millis(100));
                    tokio::select! {
                        _ = tokio::time::sleep(failure_backoff) => {}
                        changed = shutdown.changed() => {
                            if changed.is_err() || *shutdown.borrow() {
                                return Ok(());
                            }
                        }
                    }
                    failure_backoff = (failure_backoff * 2).min(Duration::from_secs(5));
                    continue;
                }
            }
            if worker.outbox_revision() != observed_revision {
                continue;
            }
            match worker.next_retry_at().await? {
                Some(next_retry_at) => {
                    let now = system_now_unix_ms()?;
                    let delay = Duration::from_millis(
                        u64::try_from(next_retry_at.saturating_sub(now).max(0)).unwrap_or(0),
                    );
                    tokio::select! {
                        changed = worker.wait_for_outbox_revision(observed_revision) => {
                            changed?;
                        }
                        _ = tokio::time::sleep(delay) => {}
                        changed = accepting_new_work.changed() => {
                            if changed.is_err() {
                                return Ok(());
                            }
                        }
                        changed = shutdown.changed() => {
                            if changed.is_err() || *shutdown.borrow() {
                                return Ok(());
                            }
                        }
                    }
                }
                None => {
                    tokio::select! {
                        changed = worker.wait_for_outbox_revision(observed_revision) => {
                            changed?;
                        }
                        changed = accepting_new_work.changed() => {
                            if changed.is_err() {
                                return Ok(());
                            }
                        }
                        changed = shutdown.changed() => {
                            if changed.is_err() || *shutdown.borrow() {
                                return Ok(());
                            }
                        }
                    }
                }
            }
        }
    }

    fn signal_activity(&self) {
        self.activity
            .send_modify(|value| *value = value.wrapping_add(1));
    }

    async fn wait_for_events(
        &self,
        request: HostRequestEnvelope,
        timeout_ms: u64,
    ) -> HostResponseEnvelope {
        let mut activity = self.activity.subscribe();
        let mut model_transport = self.runtime.watch_model_transport_for_host_worker();
        let mut response = self.runtime.handle(request.clone()).await;
        if !response.ok || response_has_events(&response) {
            return response;
        }
        let deadline = tokio::time::Instant::now() + Duration::from_millis(timeout_ms);
        loop {
            tokio::select! {
                _ = tokio::time::sleep_until(deadline) => {
                    // A recovery transaction can persist events without an in-process activity
                    // signal. Always perform one final durable read at the timeout boundary.
                    return self.runtime.handle(request.clone()).await;
                },
                changed = async {
                    tokio::select! {
                        result = activity.changed() => result,
                        result = model_transport.changed() => result,
                    }
                } => {
                    if changed.is_err() {
                        return response;
                    }
                    response = self.runtime.handle(request.clone()).await;
                    if !response.ok || response_has_events(&response) {
                        return response;
                    }
                }
            }
        }
    }

    fn route_external_tool_claim(&self, request: &mut HostRequestEnvelope) {
        let HostCommand::ClaimNextTool(command) = &mut request.command else {
            return;
        };
        for tool_name in &self.reserved_ipc_tools {
            if !command.exclude_tool_names.contains(tool_name) {
                command.exclude_tool_names.push(tool_name.clone());
            }
        }
        command.execution_route = Some(LocalAgentToolExecutionRoute::Platform);
    }

    async fn reject_external_reserved_tool_commit(
        &self,
        request: &HostRequestEnvelope,
    ) -> Option<HostResponseEnvelope> {
        let HostCommand::CommitTool(command) = &request.command else {
            return None;
        };
        let invocation = match self
            .runtime
            .get_tool_invocation_for_host_worker(&command.invocation_id)
            .await
        {
            Ok(invocation) => invocation,
            Err(error) => {
                return Some(HostResponseEnvelope::failure(
                    request.command_id.clone(),
                    HostError::new("host_internal_error", error.to_string(), true),
                ));
            }
        };
        invocation
            .filter(|invocation| invocation.execution_route != LocalAgentToolExecutionRoute::Platform)
            .map(|_| {
                HostResponseEnvelope::failure(
                    request.command_id.clone(),
                    HostError::new(
                        "reserved_command",
                        "shared-runtime tool results can only be committed by the built-in local worker",
                        false,
                    ),
                )
            })
    }

    async fn apply_hook_preflight_to_external_claim(
        &self,
        mut response: HostResponseEnvelope,
    ) -> HostResponseEnvelope {
        let Some(hooks) = self.hook_coordinator.as_ref() else {
            return response;
        };
        let invocation = match response.result.as_ref() {
            Some(HostResult::ToolClaim { claim: Some(claim) })
                if claim.preflight_outcome.is_none() =>
            {
                claim.invocation.clone()
            }
            _ => return response,
        };
        let hook_preflight = match hooks.tool_preflight_outcome(&invocation).await {
            Ok(outcome) => outcome,
            Err(error) => Some(LocalAgentToolOutcome::Failed {
                error: "trusted tool Hook preflight failed closed".to_string(),
                detail: serde_json::json!({
                    "phase": "trusted_plugin_hook",
                    "error": error,
                }),
            }),
        };
        if let (Some(outcome), Some(HostResult::ToolClaim { claim: Some(claim) })) =
            (hook_preflight, response.result.as_mut())
        {
            claim.preflight_outcome = Some(outcome);
        }
        response
    }

    async fn health_response(&self, request: HostRequestEnvelope) -> HostResponseEnvelope {
        let mut response = self.runtime.handle(request.clone()).await;
        if !response.ok {
            return response;
        }
        let empty_tool_names: &[String] = &[];
        let (include_tool_names, exclude_tool_names, execution_route) = self
            .tool_scheduler
            .as_ref()
            .map(LocalToolScheduler::claim_filter)
            .unwrap_or((None, empty_tool_names, None));
        let queued_ready_work_items = match self
            .runtime
            .ready_host_work_count(
                &self.owner_user_id,
                include_tool_names,
                exclude_tool_names,
                execution_route,
            )
            .await
        {
            Ok(count) => count,
            Err(error) => {
                return HostResponseEnvelope::failure(
                    request.command_id,
                    HostError::new("host_snapshot_failed", error.to_string(), true),
                );
            }
        };
        let active_work_items = self.work_activity.active_count();
        let admission_in_flight_work_items = self.admission_activity.active_count();
        let active_memory_sync_items = self.memory_work_activity.active_count();
        let scheduler = LocalAgentHostSchedulerSnapshot {
            maximum_concurrent_work_items: self.maximum_concurrent_work_items,
            target_concurrent_work_items: *self.target_concurrent_work_items.borrow(),
            effective_maximum_concurrent_work_items: *self
                .effective_maximum_concurrent_work_items
                .borrow(),
            pressure_level: *self.pressure_level.borrow(),
            active_work_items,
            idle_workers: self
                .maximum_concurrent_work_items
                .saturating_sub(active_work_items),
            queued_ready_work_items,
            accepting_new_work: *self.accepting_new_work.borrow(),
            memory_worker_errors: self
                .memory_worker_errors
                .load(std::sync::atomic::Ordering::Relaxed),
            active_memory_sync_items,
            admission_in_flight_work_items,
        };
        if let Some(HostResult::Health {
            scheduler: result_scheduler,
            ..
        }) = response.result.as_mut()
        {
            *result_scheduler = Some(scheduler);
        }
        response
    }

    fn update_scheduler_pressure(
        &self,
        request: HostRequestEnvelope,
        pressure_level: LocalAgentResourcePressureLevel,
        target_concurrent_work_items: usize,
    ) -> HostResponseEnvelope {
        if target_concurrent_work_items > self.maximum_concurrent_work_items {
            return HostResponseEnvelope::failure(
                request.command_id,
                HostError::new(
                    "invalid_request",
                    "scheduler target exceeds the configured maximum",
                    false,
                ),
            );
        }
        let effective_maximum_concurrent_work_items =
            effective_worker_limit(target_concurrent_work_items, pressure_level);
        self.pressure_level.send_replace(pressure_level);
        self.target_concurrent_work_items
            .send_replace(target_concurrent_work_items);
        self.effective_maximum_concurrent_work_items
            .send_replace(effective_maximum_concurrent_work_items);
        HostResponseEnvelope::success(
            request.command_id,
            HostResult::SchedulerPressureUpdated {
                pressure_level,
                target_concurrent_work_items,
                effective_maximum_concurrent_work_items,
            },
        )
    }

    async fn update_scheduler_admission(
        &self,
        request: HostRequestEnvelope,
        accepting_new_work: bool,
    ) -> HostResponseEnvelope {
        let barrier = self.admission_barrier.write().await;
        self.accepting_new_work.send_replace(accepting_new_work);
        drop(barrier);
        if accepting_new_work {
            self.wake();
        }
        HostResponseEnvelope::success(
            request.command_id,
            HostResult::SchedulerAdmissionUpdated { accepting_new_work },
        )
    }
}
