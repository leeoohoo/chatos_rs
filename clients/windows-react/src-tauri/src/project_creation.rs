mod transaction;
use transaction::*;
mod journal;
use journal::*;
#[cfg(test)]
mod tests;

use crate::{
    app_data_transaction::{create_owned_file, ensure_owned_directory},
    authentication::AuthenticationManager,
    connector_state,
    host_lifecycle::validate_owner,
    machine_resource_governor::{
        MachineResourceGovernor, MachineResourceKind, MachineResourcePriority,
    },
    workspace_index::open_project_registry,
};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs::{self, OpenOptions},
    io::Read,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tauri::{AppHandle, Manager, State};

const LEGACY_PROJECT_TYPE: &str = "software_development";
const JOURNAL_SCHEMA_VERSION: u32 = 1;
const MAXIMUM_JOURNALS: usize = 64;
const MAXIMUM_JOURNAL_DIRECTORY_ENTRIES: usize = MAXIMUM_JOURNALS * 2;
const MAXIMUM_JOURNAL_BYTES: u64 = 1_024 * 1_024;
const MAXIMUM_PENDING_SELECTIONS: usize = 32;
const SELECTION_LIFETIME: Duration = Duration::from_secs(15 * 60);

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectTypeDefinition {
    key: &'static str,
    label: &'static str,
    description: &'static str,
    category_key: &'static str,
    category_label: &'static str,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectDirectorySelection {
    selection_id: String,
    directory_name: String,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CreatedLocalProject {
    id: String,
    name: String,
    revision: i64,
    project_type_key: String,
}

#[derive(Clone, Debug)]
struct PendingSelection {
    owner_user_id: String,
    presentation_id: String,
    canonical_root: PathBuf,
    created_at: Instant,
    saving: bool,
}

#[derive(Default)]
pub struct ProjectCreationManager {
    selections: Mutex<HashMap<String, PendingSelection>>,
    closed_presentations: Mutex<HashMap<String, Instant>>,
    transaction: Arc<Mutex<()>>,
}

impl ProjectCreationManager {
    pub(crate) fn transaction_lock(&self) -> Arc<Mutex<()>> {
        Arc::clone(&self.transaction)
    }

    fn stage(
        &self,
        owner_user_id: &str,
        presentation_id: &str,
        canonical_root: PathBuf,
        directory_name: String,
    ) -> Result<ProjectDirectorySelection, String> {
        let presentation_key = presentation_key(owner_user_id, presentation_id);
        let mut closed = self
            .closed_presentations
            .lock()
            .map_err(|_| creation_error())?;
        closed.retain(|_, closed_at| closed_at.elapsed() <= SELECTION_LIFETIME);
        if closed.contains_key(&presentation_key) {
            return Err(selection_expired());
        }
        drop(closed);
        let mut selections = self.selections.lock().map_err(|_| creation_error())?;
        selections.retain(|_, selection| {
            selection.created_at.elapsed() <= SELECTION_LIFETIME
                && !(selection.owner_user_id == owner_user_id
                    && selection.presentation_id == presentation_id)
        });
        if selections.len() >= MAXIMUM_PENDING_SELECTIONS {
            return Err("待处理的文件夹选择过多，请关闭其他创建窗口后重试。".into());
        }
        let selection_id = format!("folder-selection-{}", uuid::Uuid::new_v4());
        selections.insert(
            selection_id.clone(),
            PendingSelection {
                owner_user_id: owner_user_id.to_owned(),
                presentation_id: presentation_id.to_owned(),
                canonical_root,
                created_at: Instant::now(),
                saving: false,
            },
        );
        Ok(ProjectDirectorySelection {
            selection_id,
            directory_name,
        })
    }

    fn begin_save(
        &self,
        owner_user_id: &str,
        presentation_id: &str,
        selection_id: &str,
    ) -> Result<PendingSelection, String> {
        let mut selections = self.selections.lock().map_err(|_| creation_error())?;
        selections.retain(|_, selection| selection.created_at.elapsed() <= SELECTION_LIFETIME);
        let selection = selections
            .get_mut(selection_id)
            .ok_or_else(selection_expired)?;
        if selection.owner_user_id != owner_user_id
            || selection.presentation_id != presentation_id
            || selection.saving
        {
            return Err(selection_expired());
        }
        selection.saving = true;
        Ok(selection.clone())
    }

    fn finish_save(&self, selection_id: &str, succeeded: bool) {
        let Ok(mut selections) = self.selections.lock() else {
            return;
        };
        if succeeded {
            selections.remove(selection_id);
        } else if let Some(selection) = selections.get_mut(selection_id) {
            selection.saving = false;
        }
    }

    fn discard(&self, owner_user_id: &str, presentation_id: &str) {
        if let Ok(mut closed) = self.closed_presentations.lock() {
            closed.retain(|_, closed_at| closed_at.elapsed() <= SELECTION_LIFETIME);
            if closed.len() >= MAXIMUM_PENDING_SELECTIONS * 2 {
                if let Some(oldest) = closed
                    .iter()
                    .min_by_key(|(_, closed_at)| *closed_at)
                    .map(|(key, _)| key.clone())
                {
                    closed.remove(&oldest);
                }
            }
            closed.insert(
                presentation_key(owner_user_id, presentation_id),
                Instant::now(),
            );
        }
        let Ok(mut selections) = self.selections.lock() else {
            return;
        };
        selections.retain(|_, selection| {
            selection.owner_user_id != owner_user_id
                || selection.presentation_id != presentation_id
                || selection.saving
        });
    }
}

fn presentation_key(owner_user_id: &str, presentation_id: &str) -> String {
    format!("{owner_user_id}\0{presentation_id}")
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct WorkspaceGrant {
    id: String,
    absolute_root: String,
    fingerprint: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct JournalProject {
    id: String,
    name: String,
    description: String,
    project_type_key: String,
    created_at_unix_ms: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct CreationJournal {
    schema_version: u32,
    owner_user_id: String,
    workspace: WorkspaceGrant,
    project: JournalProject,
}

#[derive(Clone, Debug)]
struct RegistryBinding {
    workspace_id: String,
    relative_root: String,
}

#[tauri::command]
pub fn list_project_types() -> Vec<ProjectTypeDefinition> {
    PROJECT_TYPES.to_vec()
}

#[tauri::command]
pub async fn pick_project_directory(
    owner_user_id: String,
    presentation_id: String,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, ProjectCreationManager>,
) -> Result<Option<ProjectDirectorySelection>, String> {
    validate_owner(&owner_user_id)?;
    validate_route_identifier(&presentation_id, "presentationId")?;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let selected = rfd::AsyncFileDialog::new()
        .set_title("选择项目根目录")
        .pick_folder()
        .await;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let Some(selected) = selected else {
        return Ok(None);
    };
    let requested = selected.path().to_path_buf();
    let (canonical_root, directory_name) =
        tauri::async_runtime::spawn_blocking(move || prepare_selected_directory(&requested))
            .await
            .map_err(|_| "文件夹选择任务异常退出。".to_owned())??;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    manager
        .stage(
            &owner_user_id,
            &presentation_id,
            canonical_root,
            directory_name,
        )
        .map(Some)
}

#[tauri::command]
pub async fn discard_project_directory_selection(
    owner_user_id: String,
    presentation_id: String,
    manager: State<'_, ProjectCreationManager>,
) -> Result<(), String> {
    validate_owner(&owner_user_id)?;
    validate_route_identifier(&presentation_id, "presentationId")?;
    manager.discard(&owner_user_id, &presentation_id);
    Ok(())
}

#[allow(clippy::too_many_arguments)]
#[tauri::command]
pub async fn create_local_project(
    app: AppHandle,
    owner_user_id: String,
    presentation_id: String,
    selection_id: String,
    name: String,
    description: String,
    project_type_key: String,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, ProjectCreationManager>,
    resources: State<'_, MachineResourceGovernor>,
) -> Result<CreatedLocalProject, String> {
    validate_owner(&owner_user_id)?;
    validate_route_identifier(&presentation_id, "presentationId")?;
    validate_route_identifier(&selection_id, "selectionId")?;
    let name = validate_project_name(name)?;
    let description = validate_project_description(description)?;
    validate_project_type(&project_type_key)?;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let _permit = resources
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    let selection = manager.begin_save(&owner_user_id, &presentation_id, &selection_id)?;
    let transaction_lock = Arc::clone(&manager.transaction);
    let app_data_directory = app.path().app_data_dir().map_err(|_| creation_error())?;
    let owner = owner_user_id.clone();
    let project_type = project_type_key.clone();
    let result = tauri::async_runtime::spawn_blocking(move || {
        let _guard = transaction_lock.lock().map_err(|_| creation_error())?;
        create_project_transaction(
            &app_data_directory,
            &owner,
            &selection,
            &name,
            &description,
            &project_type,
        )
    })
    .await
    .map_err(|_| "项目创建任务异常退出。".to_owned())?;
    manager.finish_save(&selection_id, result.is_ok());
    result
}

pub(crate) fn recover_project_creations(
    app_data_directory: &Path,
    owner_user_id: &str,
) -> Result<(), String> {
    let connector_directory = connector_directory(app_data_directory)?;
    let journal_directory = journal_directory(&connector_directory)?;
    let journals = load_journals(&journal_directory)?;
    for (path, journal) in journals {
        if journal.owner_user_id != owner_user_id {
            continue;
        }
        validate_journal(&journal)?;
        let database = connector_directory.join("Projects.sqlite3");
        let mut connection = open_project_registry(&database)?;
        ensure_journal_project(&mut connection, &journal)?;
        ensure_workspace_grant(app_data_directory, owner_user_id, &journal.workspace)?;
        let _ = remove_journal(&path);
    }
    Ok(())
}

fn validate_project_name(value: String) -> Result<String, String> {
    let value = value.trim();
    if value.is_empty() || value.len() > 1_024 || value.chars().any(char::is_control) {
        Err("请输入有效的项目名称。".into())
    } else {
        Ok(value.to_owned())
    }
}

fn validate_project_description(value: String) -> Result<String, String> {
    let value = value.trim();
    if value.len() > 16_384 || value.contains('\0') {
        Err("项目说明无效。".into())
    } else {
        Ok(value.to_owned())
    }
}

fn validate_project_type(value: &str) -> Result<(), String> {
    if PROJECT_TYPES
        .iter()
        .any(|project_type| project_type.key == value)
    {
        Ok(())
    } else {
        Err("项目类型无效。".into())
    }
}

fn validate_route_identifier(value: &str, field: &str) -> Result<(), String> {
    if value.is_empty()
        || value.trim() != value
        || value.len() > 1_024
        || value.chars().any(char::is_control)
        || value.contains('/')
        || value.contains('\\')
        || value == "."
        || value == ".."
    {
        Err(format!("{field} 无效。"))
    } else {
        Ok(())
    }
}

fn valid_relative_root(value: &str) -> bool {
    value.trim() == value
        && !value.contains('\\')
        && !value.contains(':')
        && !value.chars().any(char::is_control)
        && (value.is_empty()
            || value
                .split('/')
                .all(|component| !component.is_empty() && component != "." && component != ".."))
}

fn path_key(path: &Path) -> Result<String, String> {
    let value = path.to_str().ok_or_else(invalid_directory)?;
    #[cfg(windows)]
    let value = value.to_lowercase();
    #[cfg(not(windows))]
    let value = value.to_owned();
    Ok(value)
}

fn unix_milliseconds() -> Result<i64, String> {
    let value = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| creation_error())?
        .as_millis();
    i64::try_from(value).map_err(|_| creation_error())
}

fn sha256(value: &str) -> String {
    format!("{:x}", Sha256::digest(value.as_bytes()))
}

fn selection_expired() -> String {
    "文件夹授权已过期或属于其他创建窗口，请重新选择。".into()
}

fn invalid_directory() -> String {
    "请选择可访问的本机文件夹作为项目根目录。".into()
}

fn duplicate_project() -> String {
    "该文件夹已经注册为当前账号的项目。".into()
}

fn creation_error() -> String {
    "无法安全创建项目。".into()
}

const PROJECT_TYPES: &[ProjectTypeDefinition] = &[
    ProjectTypeDefinition {
        key: LEGACY_PROJECT_TYPE,
        label: "通用软件开发",
        description: "无法进一步归入明确形态的软件产品、服务或工程项目。",
        category_key: "software_product",
        category_label: "软件与数字产品",
    },
    ProjectTypeDefinition {
        key: "web_application",
        label: "Web 应用与网站",
        description: "面向浏览器的业务应用、门户、管理后台、官网和全栈 Web 产品。",
        category_key: "software_product",
        category_label: "软件与数字产品",
    },
    ProjectTypeDefinition {
        key: "mobile_application",
        label: "移动端应用",
        description: "iOS、Android、Flutter、React Native、PDA 和移动设备应用。",
        category_key: "software_product",
        category_label: "软件与数字产品",
    },
    ProjectTypeDefinition {
        key: "desktop_application",
        label: "桌面应用",
        description: "Windows、macOS、Linux 桌面软件、客户端和跨平台桌面产品。",
        category_key: "software_product",
        category_label: "软件与数字产品",
    },
    ProjectTypeDefinition {
        key: "backend_service",
        label: "后端服务与 API",
        description: "微服务、单体后端、开放 API、网关和集成服务。",
        category_key: "software_product",
        category_label: "软件与数字产品",
    },
    ProjectTypeDefinition {
        key: "library_sdk",
        label: "库、SDK 与开发工具",
        description: "公共库、SDK、CLI、编译工具、插件和开发者基础设施。",
        category_key: "software_product",
        category_label: "软件与数字产品",
    },
    ProjectTypeDefinition {
        key: "game_development",
        label: "游戏开发",
        description: "2D/3D 游戏、互动体验、关卡、游戏服务和内容工具链。",
        category_key: "software_product",
        category_label: "软件与数字产品",
    },
    ProjectTypeDefinition {
        key: "iot_embedded_system",
        label: "IoT 与嵌入式系统",
        description: "设备固件、边缘计算、工业协议、硬件控制和设备云。",
        category_key: "software_product",
        category_label: "软件与数字产品",
    },
    ProjectTypeDefinition {
        key: "enterprise_erp",
        label: "ERP 企业资源计划",
        description: "覆盖财务、采购、销售、库存、制造、人力或项目核算的企业系统。",
        category_key: "enterprise_system",
        category_label: "企业业务系统",
    },
    ProjectTypeDefinition {
        key: "warehouse_management_system",
        label: "WMS 仓储管理系统",
        description: "覆盖入库、上架、库存、补货、波次、拣选、复核、出库和盘点的仓储系统。",
        category_key: "enterprise_system",
        category_label: "企业业务系统",
    },
    ProjectTypeDefinition {
        key: "customer_relationship_management",
        label: "CRM 客户关系管理",
        description: "覆盖线索、客户、联系人、商机、报价、活动和客户成功的业务系统。",
        category_key: "enterprise_system",
        category_label: "企业业务系统",
    },
    ProjectTypeDefinition {
        key: "manufacturing_execution_system",
        label: "MES 制造执行系统",
        description: "覆盖工单、BOM、工艺、在制品、质量、追溯、设备和生产绩效的制造系统。",
        category_key: "enterprise_system",
        category_label: "企业业务系统",
    },
    ProjectTypeDefinition {
        key: "ecommerce_platform",
        label: "电商与交易平台",
        description: "商城、交易中台、订单、支付、促销、履约、售后和多渠道零售系统。",
        category_key: "enterprise_system",
        category_label: "企业业务系统",
    },
    ProjectTypeDefinition {
        key: "data_analysis",
        label: "数据分析",
        description: "数据清洗、探索分析、指标体系、报表、可视化和决策结论。",
        category_key: "data_research",
        category_label: "数据、AI 与研究",
    },
    ProjectTypeDefinition {
        key: "data_engineering_platform",
        label: "数据工程与平台",
        description: "数据仓库、湖仓、ETL/ELT、流处理、调度、数据质量和数据服务。",
        category_key: "data_research",
        category_label: "数据、AI 与研究",
    },
    ProjectTypeDefinition {
        key: "machine_learning_system",
        label: "机器学习与模型系统",
        description: "训练、评估、推理、推荐、搜索、预测和 MLOps 系统。",
        category_key: "data_research",
        category_label: "数据、AI 与研究",
    },
    ProjectTypeDefinition {
        key: "research",
        label: "研究调研",
        description: "资料调研、竞品分析、学术研究、行业研究和可行性论证。",
        category_key: "data_research",
        category_label: "数据、AI 与研究",
    },
    ProjectTypeDefinition {
        key: "product_design",
        label: "产品与体验设计",
        description: "产品方案、用户旅程、信息架构、交互、视觉和服务设计。",
        category_key: "design_content",
        category_label: "设计、内容与知识",
    },
    ProjectTypeDefinition {
        key: "design_system_brand",
        label: "设计系统与品牌",
        description: "设计 Token、组件库、品牌识别、视觉规范和多端一致性建设。",
        category_key: "design_content",
        category_label: "设计、内容与知识",
    },
    ProjectTypeDefinition {
        key: "novel_writing",
        label: "小说创作",
        description: "长篇、短篇、连载小说和其他叙事作品。",
        category_key: "design_content",
        category_label: "设计、内容与知识",
    },
    ProjectTypeDefinition {
        key: "general_writing",
        label: "专业写作",
        description: "文章、报告、白皮书、演讲稿、脚本和非虚构内容。",
        category_key: "design_content",
        category_label: "设计、内容与知识",
    },
    ProjectTypeDefinition {
        key: "documentation",
        label: "文档与知识库",
        description: "产品文档、API 文档、操作手册、教程、规范和知识库。",
        category_key: "design_content",
        category_label: "设计、内容与知识",
    },
    ProjectTypeDefinition {
        key: "marketing_content",
        label: "市场、品牌与增长内容",
        description: "营销活动、品牌传播、社媒、增长实验和销售内容。",
        category_key: "design_content",
        category_label: "设计、内容与知识",
    },
    ProjectTypeDefinition {
        key: "automation",
        label: "自动化、Agent 与集成",
        description: "工作流、脚本、Agent、MCP、机器人和重复任务自动化。",
        category_key: "operations_delivery",
        category_label: "自动化、运营与交付",
    },
    ProjectTypeDefinition {
        key: "operations",
        label: "运营与持续服务",
        description: "产品运营、平台运营、内容运营、客户运营和持续服务。",
        category_key: "operations_delivery",
        category_label: "自动化、运营与交付",
    },
    ProjectTypeDefinition {
        key: "implementation_migration",
        label: "实施、迁移与上线",
        description: "企业软件实施、数据迁移、系统切换、培训、UAT 和上线交接。",
        category_key: "operations_delivery",
        category_label: "自动化、运营与交付",
    },
    ProjectTypeDefinition {
        key: "general",
        label: "通用项目",
        description: "尚不属于其他明确类别的协作项目。",
        category_key: "general",
        category_label: "通用项目",
    },
];
