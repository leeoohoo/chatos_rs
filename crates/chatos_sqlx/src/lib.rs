// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Share one PostgreSQL driver configuration across the independent workspaces.
//! SQLx derives and embedded migrations resolve their types through `::sqlx`.
pub use sqlx::*;
pub use sqlx_core::migrate;
pub use sqlx_macros::migrate;
