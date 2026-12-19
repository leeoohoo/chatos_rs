use super::{
    classify_error, health_check, request, terminate, HostCommand, HostManager, HostResult,
    LocalAgentResourcePressureLevel, ManagedHost,
};
use chatos_local_agent_protocol::{LocalAgentHostSchedulerSnapshot, SetSchedulerPressureCommand};

impl HostManager {
    pub(super) async fn current_scheduler_pressure(&self) -> LocalAgentResourcePressureLevel {
        *self.scheduler_pressure.lock().await
    }

    pub(crate) async fn update_scheduler_pressure(
        &self,
        pressure_level: LocalAgentResourcePressureLevel,
    ) -> Result<(), String> {
        *self.scheduler_pressure.lock().await = pressure_level;
        self.apply_scheduler_update(pressure_level, None)
            .await
            .map(|_| ())
    }

    pub(crate) async fn update_scheduler_target(&self, target: usize) -> Result<bool, String> {
        let pressure = self.current_scheduler_pressure().await;
        self.apply_scheduler_update(pressure, Some(target)).await
    }

    async fn apply_scheduler_update(
        &self,
        pressure_level: LocalAgentResourcePressureLevel,
        requested_target: Option<usize>,
    ) -> Result<bool, String> {
        let mut process = self.process.lock().await;
        let Some(host) = process.as_mut() else {
            return Ok(false);
        };
        let Some(current) = host.scheduler.clone() else {
            terminate(host).await;
            *process = None;
            drop(process);
            *self.model_catalog.lock().await = None;
            self.approval_sessions.reset();
            return Err("Local Agent Host scheduler snapshot is unavailable.".to_string());
        };
        let target = requested_target.unwrap_or(current.target_concurrent_work_items);
        if !(1..=current.maximum_concurrent_work_items).contains(&target) {
            return Ok(false);
        }
        let response = request(
            host,
            HostCommand::SetSchedulerPressure(SetSchedulerPressureCommand {
                pressure_level,
                target_concurrent_work_items: target,
            }),
        )
        .await;
        let valid = match response {
            Ok(HostResult::SchedulerPressureUpdated {
                pressure_level: applied,
                target_concurrent_work_items: applied_target,
                effective_maximum_concurrent_work_items,
            }) if applied == pressure_level
                && applied_target == target
                && (1..=current.maximum_concurrent_work_items)
                    .contains(&effective_maximum_concurrent_work_items)
                && effective_maximum_concurrent_work_items <= applied_target =>
            {
                if let Some(scheduler) = host.scheduler.as_mut() {
                    scheduler.pressure_level = applied;
                    scheduler.target_concurrent_work_items = applied_target;
                    scheduler.effective_maximum_concurrent_work_items =
                        effective_maximum_concurrent_work_items;
                }
                return Ok(true);
            }
            Ok(_) => "Local Agent Host scheduler pressure response is invalid.".to_string(),
            Err(error) => error.message,
        };
        terminate(host).await;
        *process = None;
        drop(process);
        *self.model_catalog.lock().await = None;
        self.approval_sessions.reset();
        self.diagnostics
            .record("host_scheduler_update", classify_error(&valid))
            .await;
        Err(valid)
    }

    pub(crate) async fn scheduler_snapshot(&self) -> Option<LocalAgentHostSchedulerSnapshot> {
        let mut process = self.process.lock().await;
        let host = process.as_mut()?;
        if let Err(error) = health_check(host).await {
            terminate(host).await;
            *process = None;
            drop(process);
            *self.model_catalog.lock().await = None;
            self.approval_sessions.reset();
            self.diagnostics
                .record("host_scheduler_snapshot", classify_error(&error))
                .await;
            return None;
        }
        host.scheduler.clone()
    }
}

pub(super) async fn apply_scheduler_pressure(
    host: &mut ManagedHost,
    pressure_level: LocalAgentResourcePressureLevel,
) -> Result<(), String> {
    let target_concurrent_work_items = host
        .scheduler
        .as_ref()
        .map(|scheduler| scheduler.target_concurrent_work_items)
        .unwrap_or(1);
    match request(
        host,
        HostCommand::SetSchedulerPressure(SetSchedulerPressureCommand {
            pressure_level,
            target_concurrent_work_items,
        }),
    )
    .await
    .map_err(|error| error.message)?
    {
        HostResult::SchedulerPressureUpdated {
            pressure_level: applied,
            target_concurrent_work_items: applied_target,
            effective_maximum_concurrent_work_items,
        } if applied == pressure_level
            && applied_target == target_concurrent_work_items
            && (1..=16).contains(&effective_maximum_concurrent_work_items) =>
        {
            if let Some(scheduler) = host.scheduler.as_mut() {
                scheduler.pressure_level = applied;
                scheduler.target_concurrent_work_items = applied_target;
                scheduler.effective_maximum_concurrent_work_items =
                    effective_maximum_concurrent_work_items;
            }
            Ok(())
        }
        _ => Err("Local Agent Host scheduler pressure response is invalid.".to_string()),
    }
}
