mod commands;
pub(crate) use commands::*;
mod ranking;
use ranking::*;
mod applications;
use applications::*;
#[cfg(test)]
mod tests;

use rusqlite::{params, Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use std::{
    cmp::Ordering,
    collections::{BTreeMap, HashMap, VecDeque},
    fs::{self, File},
    io::Read,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering as AtomicOrdering},
        Arc, Mutex,
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tauri::{AppHandle, Emitter, Manager, State, WebviewUrl, WebviewWindowBuilder};
use unicode_normalization::UnicodeNormalization;
use uuid::Uuid;

mod file_search;

use file_search::{search_files, SearchCancellation};

use crate::{
    app_data_transaction::{ensure_owned_directory, replace_owned_file},
    authentication::AuthenticationManager,
    general_settings::GeneralSettingsStore,
    global_utilities::{dispatch_action, GlobalUtilityAction, GlobalUtilityPreferencesStore},
    host_lifecycle::validate_owner,
    machine_resource_governor::{
        MachineResourceGovernor, MachineResourceKind, MachineResourcePriority,
    },
};

const WINDOW_LABEL: &str = "quick-search";
const USAGE_FILE_VERSION: u32 = 1;
const MAXIMUM_USAGE_FILE_BYTES: u64 = 256 * 1_024;
const MAXIMUM_USAGE_RECORDS: usize = 512;
const MAXIMUM_QUERY_CHARACTERS: usize = 256;
const MAXIMUM_MEMORY_RESULTS: usize = 36;
const MAXIMUM_TOTAL_RESULTS: usize = 50;
const MAXIMUM_APPLICATION_RECORDS: usize = 4_096;
const MAXIMUM_SEARCH_DIRECTORIES: usize = 10_000;
const FILE_SEARCH_TIMEOUT: Duration = Duration::from_secs(3);

#[derive(Clone)]
pub(crate) struct QuickSearchManager {
    data_directory: PathBuf,
    usage_path: PathBuf,
    inner: Arc<Mutex<QuickSearchRuntime>>,
    search_generation: Arc<AtomicU64>,
}

#[derive(Default)]
struct QuickSearchRuntime {
    presentation: Option<QuickSearchPresentation>,
    applications: Option<Vec<ApplicationRecord>>,
    usage: BTreeMap<String, UsageRecord>,
}

struct QuickSearchPresentation {
    id: Uuid,
    owner_user_id: String,
    latest_request_id: u64,
    actions: HashMap<Uuid, SearchAction>,
}

#[derive(Clone, Debug)]
struct ApplicationRecord {
    title: String,
    subtitle: Option<String>,
    path: PathBuf,
}

#[derive(Clone, Debug)]
enum SearchAction {
    OpenProject(String),
    OpenContact(String),
    OpenApplication(PathBuf),
    OpenFile(PathBuf),
    BuiltIn(BuiltInAction),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum BuiltInAction {
    Screenshot,
    ScreenRecording,
    ClipboardHistory,
    OpenSettings,
    OpenRuntimePermissions,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SearchScope {
    All,
    Actions,
    ChatOs,
    Files,
}

#[derive(Clone, Debug)]
struct RankedResult {
    kind: ResultKind,
    title: String,
    subtitle: Option<String>,
    icon: ResultIcon,
    score: f64,
    action: SearchAction,
}

#[derive(Clone, Copy, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
enum ResultKind {
    ChatOs,
    Application,
    File,
    Action,
}

#[derive(Clone, Copy, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
enum ResultIcon {
    Project,
    Contact,
    Application,
    File,
    Folder,
    Screenshot,
    ScreenRecording,
    Clipboard,
    Settings,
    Permissions,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct UsageRecord {
    last_used_at_unix_seconds: f64,
    count: u64,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct UsageFile {
    version: u32,
    records: BTreeMap<String, UsageRecord>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct QuickSearchBootstrap {
    presentation_id: String,
    language: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct QuickSearchQueryInput {
    presentation_id: String,
    query: String,
    request_id: u64,
    include_files: bool,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct QuickSearchSnapshot {
    presentation_id: String,
    request_id: u64,
    results: Vec<QuickSearchResultProjection>,
    is_file_search_timed_out: bool,
    diagnostic: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct QuickSearchResultProjection {
    id: String,
    kind: ResultKind,
    title: String,
    subtitle: Option<String>,
    icon: ResultIcon,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ExecuteQuickSearchInput {
    presentation_id: String,
    result_id: String,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct QuickSearchNavigationRequested {
    owner_user_id: String,
    destination: NavigationDestination,
    resource_id: Option<String>,
}

#[derive(Clone, Copy, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
enum NavigationDestination {
    Project,
    Contact,
    Settings,
    RuntimePermissions,
}

struct SearchBuild {
    results: Vec<RankedResult>,
    file_search_timed_out: bool,
    source_issue: bool,
}

struct QueryContext {
    owner_user_id: String,
    usage: BTreeMap<String, UsageRecord>,
    applications: Option<Vec<ApplicationRecord>>,
    cancellation: SearchCancellation,
}

impl QuickSearchManager {
    pub(crate) fn new(data_directory: PathBuf) -> Self {
        let usage_path = data_directory
            .join("preferences")
            .join("quick-search-usage.json");
        let usage = load_usage(&usage_path).unwrap_or_default();
        Self {
            data_directory,
            usage_path,
            search_generation: Arc::new(AtomicU64::new(0)),
            inner: Arc::new(Mutex::new(QuickSearchRuntime {
                usage,
                ..QuickSearchRuntime::default()
            })),
        }
    }

    pub(crate) fn begin(&self, owner_user_id: &str) -> Result<Uuid, String> {
        validate_owner(owner_user_id)?;
        self.search_generation.fetch_add(1, AtomicOrdering::AcqRel);
        let mut inner = self.inner.lock().map_err(|_| search_error())?;
        let id = Uuid::new_v4();
        inner.presentation = Some(QuickSearchPresentation {
            id,
            owner_user_id: owner_user_id.to_owned(),
            latest_request_id: 0,
            actions: HashMap::new(),
        });
        Ok(id)
    }

    fn bootstrap(&self) -> Result<(Uuid, String), String> {
        let inner = self.inner.lock().map_err(|_| search_error())?;
        let presentation = inner
            .presentation
            .as_ref()
            .ok_or_else(|| "快捷搜索窗口已经关闭。".to_owned())?;
        Ok((presentation.id, presentation.owner_user_id.clone()))
    }

    fn start_query(&self, presentation_id: Uuid, request_id: u64) -> Result<QueryContext, String> {
        if request_id == 0 {
            return Err("快捷搜索请求无效。".into());
        }
        let mut inner = self.inner.lock().map_err(|_| search_error())?;
        let owner_user_id = {
            let presentation = require_presentation_mut(&mut inner, presentation_id)?;
            if request_id <= presentation.latest_request_id {
                return Err("快捷搜索内容已经变化。".into());
            }
            presentation.latest_request_id = request_id;
            presentation.owner_user_id.clone()
        };
        let expected = self
            .search_generation
            .fetch_add(1, AtomicOrdering::AcqRel)
            .wrapping_add(1);
        Ok(QueryContext {
            owner_user_id,
            usage: inner.usage.clone(),
            applications: inner.applications.clone(),
            cancellation: SearchCancellation::new(Arc::clone(&self.search_generation), expected),
        })
    }

    fn cache_applications(&self, applications: Vec<ApplicationRecord>) -> Result<(), String> {
        let mut inner = self.inner.lock().map_err(|_| search_error())?;
        if inner.applications.is_none() {
            inner.applications = Some(applications);
        }
        Ok(())
    }

    fn publish(
        &self,
        presentation_id: Uuid,
        request_id: u64,
        build: SearchBuild,
        english: bool,
    ) -> Result<QuickSearchSnapshot, String> {
        let mut inner = self.inner.lock().map_err(|_| search_error())?;
        let presentation = require_presentation_mut(&mut inner, presentation_id)?;
        if presentation.latest_request_id != request_id {
            return Err("快捷搜索内容已经变化。".into());
        }
        let mut actions = HashMap::with_capacity(build.results.len());
        let results = build
            .results
            .into_iter()
            .map(|result| {
                let id = Uuid::new_v4();
                actions.insert(id, result.action);
                QuickSearchResultProjection {
                    id: id.to_string(),
                    kind: result.kind,
                    title: result.title,
                    subtitle: result.subtitle,
                    icon: result.icon,
                }
            })
            .collect();
        presentation.actions = actions;
        let diagnostic = if build.file_search_timed_out {
            Some(localized(
                english,
                "文件搜索已达到 3 秒上限，已显示当前结果。",
                "File search reached the 3-second limit. Showing current results.",
            ))
        } else if build.source_issue {
            Some(localized(
                english,
                "部分本机来源暂时不可用，已显示其余可信结果。",
                "Some local sources are unavailable. Showing the remaining trusted results.",
            ))
        } else {
            None
        };
        Ok(QuickSearchSnapshot {
            presentation_id: presentation_id.to_string(),
            request_id,
            results,
            is_file_search_timed_out: build.file_search_timed_out,
            diagnostic,
        })
    }

    fn resolve_action(
        &self,
        presentation_id: Uuid,
        result_id: Uuid,
    ) -> Result<(String, SearchAction), String> {
        let inner = self.inner.lock().map_err(|_| search_error())?;
        let presentation = require_presentation(&inner, presentation_id)?;
        let action = presentation
            .actions
            .get(&result_id)
            .cloned()
            .ok_or_else(|| "快捷搜索结果已经失效。".to_owned())?;
        Ok((presentation.owner_user_id.clone(), action))
    }

    fn record_usage(&self, usage_key: String) -> Result<(), String> {
        let records = {
            let mut inner = self.inner.lock().map_err(|_| search_error())?;
            let record = inner.usage.entry(usage_key).or_insert(UsageRecord {
                last_used_at_unix_seconds: 0.0,
                count: 0,
            });
            record.last_used_at_unix_seconds = now_unix_seconds();
            record.count = record.count.saturating_add(1);
            prune_usage(&mut inner.usage);
            inner.usage.clone()
        };
        save_usage(&self.usage_path, &records)
    }

    pub(crate) fn discard(&self) -> Result<(), String> {
        self.search_generation.fetch_add(1, AtomicOrdering::AcqRel);
        let mut inner = self.inner.lock().map_err(|_| search_error())?;
        inner.presentation = None;
        Ok(())
    }
}

#[tauri::command]
pub(crate) async fn load_quick_search(
    authentication: State<'_, AuthenticationManager>,
    general_settings: State<'_, GeneralSettingsStore>,
    manager: State<'_, QuickSearchManager>,
) -> Result<QuickSearchBootstrap, String> {
    let (presentation_id, owner_user_id) = manager.bootstrap()?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let language = general_settings.interface_language(&owner_user_id)?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    Ok(QuickSearchBootstrap {
        presentation_id: presentation_id.to_string(),
        language,
    })
}

#[tauri::command]
pub(crate) async fn query_quick_search(
    input: QuickSearchQueryInput,
    authentication: State<'_, AuthenticationManager>,
    general_settings: State<'_, GeneralSettingsStore>,
    manager: State<'_, QuickSearchManager>,
    resources: State<'_, MachineResourceGovernor>,
) -> Result<QuickSearchSnapshot, String> {
    validate_query(&input.query)?;
    let presentation_id = parse_id(&input.presentation_id)?;
    let context = manager.start_query(presentation_id, input.request_id)?;
    let owner_user_id = context.owner_user_id;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let language = general_settings.interface_language(&owner_user_id)?;
    let english = language == "en-US";
    let data_directory = manager.data_directory.clone();
    let search_owner_user_id = owner_user_id.clone();
    let query = input.query;
    let include_files = input.include_files;
    let cancellation = context.cancellation;
    let _permit = resources
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await
        .map_err(|_| search_error())?;
    let build = tauri::async_runtime::spawn_blocking(move || {
        build_results(
            &data_directory,
            &search_owner_user_id,
            &query,
            include_files,
            context.applications,
            &context.usage,
            english,
            &cancellation,
        )
    })
    .await
    .map_err(|_| search_error())?;
    if let Some(applications) = build.1 {
        manager.cache_applications(applications)?;
    }
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    manager.publish(presentation_id, input.request_id, build.0, english)
}

fn prune_usage(records: &mut BTreeMap<String, UsageRecord>) {
    if records.len() <= MAXIMUM_USAGE_RECORDS {
        return;
    }
    let mut ordered = records
        .iter()
        .map(|(key, value)| (key.clone(), value.last_used_at_unix_seconds))
        .collect::<Vec<_>>();
    ordered.sort_by(|left, right| {
        right
            .1
            .partial_cmp(&left.1)
            .unwrap_or(Ordering::Equal)
            .then_with(|| left.0.cmp(&right.0))
    });
    let retained = ordered
        .into_iter()
        .take(MAXIMUM_USAGE_RECORDS)
        .map(|(key, _)| key)
        .collect::<std::collections::BTreeSet<_>>();
    records.retain(|key, _| retained.contains(key));
}

fn require_presentation(
    runtime: &QuickSearchRuntime,
    presentation_id: Uuid,
) -> Result<&QuickSearchPresentation, String> {
    runtime
        .presentation
        .as_ref()
        .filter(|presentation| presentation.id == presentation_id)
        .ok_or_else(|| "快捷搜索窗口已经变化，请重试。".to_owned())
}

fn require_presentation_mut(
    runtime: &mut QuickSearchRuntime,
    presentation_id: Uuid,
) -> Result<&mut QuickSearchPresentation, String> {
    runtime
        .presentation
        .as_mut()
        .filter(|presentation| presentation.id == presentation_id)
        .ok_or_else(|| "快捷搜索窗口已经变化，请重试。".to_owned())
}

fn parse_id(value: &str) -> Result<Uuid, String> {
    Uuid::parse_str(value).map_err(|_| "快捷搜索请求无效。".into())
}

fn localized(english: bool, chinese: &str, english_value: &str) -> String {
    if english { english_value } else { chinese }.to_owned()
}

fn now_unix_seconds() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
}

fn search_error() -> String {
    "无法读取快捷搜索数据。".into()
}
