use super::super::runtime_api_base_url;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};

pub(super) fn directory() -> Result<PathBuf, String> {
    let root = dirs::data_local_dir().ok_or("本机模型目录不可用。")?;
    Ok(root
        .join("ChatOS")
        .join("DeviceModels")
        .join(digest(&runtime_api_base_url())))
}

pub(super) fn digest(value: &str) -> String {
    format!("{:x}", Sha256::digest(value.as_bytes()))
}

pub(super) fn atomic_write(path: &Path, data: &impl Serialize) -> Result<(), String> {
    let dir = path.parent().ok_or("本机模型目录不可用。")?;
    std::fs::create_dir_all(dir).map_err(|_| "无法创建本机模型目录。")?;
    let mut file = tempfile::NamedTempFile::new_in(dir).map_err(|_| "无法写入本机模型配置。")?;
    serde_json::to_writer(file.as_file_mut(), data).map_err(|_| "无法编码本机模型配置。")?;
    file.as_file()
        .sync_all()
        .map_err(|_| "无法保存本机模型配置。")?;
    file.persist(path).map_err(|_| "无法替换本机模型配置。")?;
    Ok(())
}
