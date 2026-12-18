use super::*;

impl MediaStudioWorkflowStore {
    pub(crate) fn new(app_data_directory: PathBuf) -> Result<Self, String> {
        let root = app_data_directory.join("MediaStudio").join("Workflows");
        ensure_owned_directory(&root).map_err(|_| "无法创建工作流目录。".to_owned())?;
        Ok(Self {
            root,
            write_lock: Arc::new(Mutex::new(())),
        })
    }

    pub(crate) fn list(&self, owner: &str) -> Result<Vec<MediaWorkflow>, String> {
        validate_owner(owner)?;
        let directory = self.owner_directory(owner);
        if !directory.exists() {
            return Ok(Vec::new());
        }
        let mut workflows = Vec::new();
        for entry in fs::read_dir(&directory).map_err(|_| "无法读取工作流目录。")? {
            let path = entry.map_err(|_| "无法读取工作流目录。")?.path();
            if !is_plain_directory(&path) {
                continue;
            }
            let Ok(workflow) = self.load(&path, owner) else {
                continue;
            };
            workflows.push(workflow);
        }
        workflows.sort_by(|left, right| right.updated_at_unix_ms.cmp(&left.updated_at_unix_ms));
        Ok(workflows)
    }

    pub(crate) fn save(&self, owner: &str, workflow: &MediaWorkflow) -> Result<bool, String> {
        validate_owner(owner)?;
        validate_workflow(workflow)?;
        let _write_guard = self
            .write_lock
            .lock()
            .map_err(|_| "工作流保存状态不可用。".to_owned())?;
        let folder = self.workflow_directory(owner, &workflow.id)?;
        let manifest = folder.join("workflow.json");
        let previous_manifest_modified_at = fs::symlink_metadata(&manifest)
            .ok()
            .and_then(|metadata| metadata.modified().ok());
        if manifest.exists() {
            let saved = self.load(&folder, owner)?;
            if saved.updated_at_unix_ms > workflow.updated_at_unix_ms {
                return Ok(false);
            }
        }
        let assets = folder.join("assets");
        ensure_owned_directory(&assets).map_err(|_| "无法创建工作流资产目录。".to_owned())?;
        let bytes = serde_json::to_vec(workflow).map_err(|_| "无法编码工作流。".to_owned())?;
        if bytes.len() > MAXIMUM_MANIFEST_BYTES {
            return Err("工作流清单过大。".into());
        }
        replace_owned_file(&folder, &manifest, ".workflow-", &bytes)
            .map_err(|_| "无法保存工作流。".to_owned())?;
        self.cleanup_assets(&assets, workflow, previous_manifest_modified_at)?;
        Ok(true)
    }

    pub(crate) fn delete(&self, owner: &str, id: &str) -> Result<(), String> {
        validate_owner(owner)?;
        let _write_guard = self
            .write_lock
            .lock()
            .map_err(|_| "工作流保存状态不可用。".to_owned())?;
        let id = Uuid::parse_str(id).map_err(|_| "工作流标识无效。".to_owned())?;
        let folder = self.owner_directory(owner).join(id.to_string());
        if !folder.exists() {
            return Ok(());
        }
        if !is_plain_directory(&folder) {
            return Err("工作流目录无效。".into());
        }
        fs::remove_dir_all(folder).map_err(|_| "无法删除工作流。".to_owned())
    }

    pub(crate) fn temporary_cleanup_root(&self) -> PathBuf {
        self.root.join("Accounts")
    }

    pub(crate) fn resolve_images(
        &self,
        owner: &str,
        references: &[MediaWorkflowImageReference],
        workflow_id: &str,
    ) -> Result<Vec<super::super::provider::ImageGenerationInput>, String> {
        validate_owner(owner)?;
        let folder = self.workflow_directory_for_read(owner, workflow_id)?;
        let assets = folder.join("assets");
        references
            .iter()
            .map(|reference| {
                let path = assets.join(&reference.filename);
                let metadata =
                    fs::symlink_metadata(&path).map_err(|_| "工作流参考图不存在。".to_owned())?;
                if !metadata.is_file()
                    || metadata.file_type().is_symlink()
                    || metadata.len() != reference.byte_count as u64
                {
                    return Err("工作流参考图无效。".into());
                }
                let bytes = fs::read(&path).map_err(|_| "工作流参考图读取失败。".to_owned())?;
                if bytes.len() != reference.byte_count {
                    return Err("工作流参考图大小已变化。".into());
                }
                Ok(super::super::provider::ImageGenerationInput {
                    name: reference.name.clone(),
                    mime_type: reference.mime_type.clone(),
                    bytes,
                })
            })
            .collect()
    }

    pub(super) fn load(&self, folder: &Path, owner: &str) -> Result<MediaWorkflow, String> {
        let manifest = folder.join("workflow.json");
        let metadata =
            fs::symlink_metadata(&manifest).map_err(|_| "工作流清单无效。".to_owned())?;
        if !metadata.is_file()
            || metadata.file_type().is_symlink()
            || metadata.len() as usize > MAXIMUM_MANIFEST_BYTES
        {
            return Err("工作流清单无效。".into());
        }
        let bytes = fs::read(&manifest).map_err(|_| "工作流清单无效。".to_owned())?;
        let mut workflow: MediaWorkflow =
            serde_json::from_slice(&bytes).map_err(|_| "工作流清单无效。".to_owned())?;
        normalize_legacy_workflow_defaults(&mut workflow);
        if workflow.id
            != folder
                .file_name()
                .and_then(|v| v.to_str())
                .unwrap_or_default()
        {
            return Err("工作流清单标识不匹配。".into());
        }
        validate_workflow(&workflow)?;
        self.resolve_images(
            owner,
            &workflow
                .input_images
                .iter()
                .chain(
                    workflow
                        .nodes
                        .iter()
                        .flat_map(|node| node.reference_images.iter()),
                )
                .cloned()
                .collect::<Vec<_>>(),
            &workflow.id,
        )?;
        Ok(workflow)
    }

    pub(super) fn cleanup_assets(
        &self,
        assets: &Path,
        workflow: &MediaWorkflow,
        previous_manifest_modified_at: Option<SystemTime>,
    ) -> Result<(), String> {
        let referenced: HashSet<&str> = workflow
            .input_images
            .iter()
            .chain(
                workflow
                    .nodes
                    .iter()
                    .flat_map(|node| node.reference_images.iter()),
            )
            .map(|reference| reference.filename.as_str())
            .collect();
        for entry in fs::read_dir(assets).map_err(|_| "无法读取工作流资产目录。".to_owned())?
        {
            let path = entry.map_err(|_| "无法读取工作流资产目录。")?.path();
            let name = path
                .file_name()
                .and_then(|v| v.to_str())
                .unwrap_or_default();
            if referenced.contains(name) {
                continue;
            }
            if !is_plain_file(&path) {
                return Err("工作流资产无效。".into());
            }
            let Some(previous_manifest_modified_at) = previous_manifest_modified_at else {
                continue;
            };
            let modified_at = fs::symlink_metadata(&path)
                .and_then(|metadata| metadata.modified())
                .map_err(|_| "无法读取工作流资产时间。".to_owned())?;
            if modified_at > previous_manifest_modified_at {
                continue;
            }
            fs::remove_file(path).map_err(|_| "无法清理工作流资产。".to_owned())?;
        }
        Ok(())
    }

    pub(super) fn owner_directory(&self, owner: &str) -> PathBuf {
        self.root
            .join("Accounts")
            .join(super::super::history::owner_hash(owner))
    }

    pub(super) fn workflow_directory(&self, owner: &str, id: &str) -> Result<PathBuf, String> {
        let id = Uuid::parse_str(id).map_err(|_| "工作流标识无效。".to_owned())?;
        let directory = self.owner_directory(owner).join(id.to_string());
        ensure_owned_directory(&directory).map_err(|_| "无法创建工作流目录。".to_owned())?;
        Ok(directory)
    }

    pub(super) fn workflow_directory_for_read(
        &self,
        owner: &str,
        id: &str,
    ) -> Result<PathBuf, String> {
        let id = Uuid::parse_str(id).map_err(|_| "工作流标识无效。".to_owned())?;
        let directory = self.owner_directory(owner).join(id.to_string());
        if !is_plain_directory(&directory) {
            return Err("工作流不存在。".into());
        }
        Ok(directory)
    }
}

pub(super) fn is_plain_directory(path: &Path) -> bool {
    fs::symlink_metadata(path)
        .map(|metadata| metadata.is_dir() && !metadata.file_type().is_symlink())
        .unwrap_or(false)
}

pub(super) fn is_plain_file(path: &Path) -> bool {
    fs::symlink_metadata(path)
        .map(|metadata| metadata.is_file() && !metadata.file_type().is_symlink())
        .unwrap_or(false)
}
