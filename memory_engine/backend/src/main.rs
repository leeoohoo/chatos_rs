// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

mod api;

// Exercise historical database contracts in tests without linking their
// routers, model resolution or queues into the deployed service.
#[cfg(test)]
include!("historical_contracts.rs");

#[tokio::main]
async fn main() -> Result<(), String> {
    chatos_service_runtime::load_service_dotenv(std::path::Path::new(env!("CARGO_MANIFEST_DIR")));

    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "memory_engine=info,axum=info".into()),
        )
        .init();

    api::device_sync::serve().await
}
