// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

// Only a subset of the old jobs is called by historical data fixtures.
macro_rules! historical_modules {
    ($($name:ident),* $(,)?) => {
        $(
            #[allow(dead_code, unused_imports)]
            mod $name;
        )*
    };
}

historical_modules! {
    ai,
    cloud_agent_queue,
    config,
    db,
    derived_event_queue,
    internal_tls,
    jobs,
    models,
    partition_rebuild_queue,
    pressure,
    reliability_audit,
    repositories,
    rollup_queue,
    services,
    state,
    subject_memory_queue,
    summary_queue,
}
