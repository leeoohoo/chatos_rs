// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::collections::{BTreeMap, BTreeSet};

use chrono::Utc;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use chatos_config_sdk::{ConfigSnapshot, PlatformPressureLevel};
use chatos_service_runtime::{build_http_client, HttpClientTimeouts};

use crate::catalog::{
    builtin_definitions, PLATFORM_PRESSURE_LEVEL_CONFIG_KEY, RETIRED_CONFIG_KEYS,
    RETIRED_CONFIG_KEY_PREFIXES, RETIRED_CONFIG_SERVICES, USER_PREFERENCE_CONFIG_KEYS,
};
use crate::config::AppConfig;
use crate::models::{
    ActiveReleaseRecord, AuditEventRecord, ConfigDefinitionRecord, ConfigDraftRecord,
    ConfigReleaseRecord, CurrentUser, CustomDefinitionRequest, EffectiveConfigResponse,
    PlatformPressureStateRecord, ServiceInstanceRecord, ValidationResponse,
};
use crate::store::AppStore;
use chatos_service_runtime::config_sources::{MOVED_KEYS, POLICIES};

#[derive(Clone)]
pub struct AppState {
    pub config: AppConfig,
    pub store: AppStore,
    http: reqwest::Client,
}

mod consul;
mod initialization;
mod maintenance;
pub mod pressure_controller;
mod releases;
mod support;
#[cfg(test)]
mod tests;

use self::support::*;
