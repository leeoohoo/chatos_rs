use super::{optional_bool, optional_usize, ExecutionError};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::Read,
    path::{Path, PathBuf},
    time::UNIX_EPOCH,
};

const MAXIMUM_READ_BYTES: u64 = 2 * 1_024 * 1_024;
const MAXIMUM_SEARCH_ENTRIES: usize = 100_000;
const MAXIMUM_SEARCH_CHILDREN_PER_DIRECTORY: usize = 10_000;
const IGNORED_DIRECTORIES: [&str; 13] = [
    ".git",
    ".build",
    ".cache",
    ".next",
    ".idea",
    ".vscode",
    "node_modules",
    "DerivedData",
    "Pods",
    "target",
    "dist",
    "build",
    "vendor",
];

pub(super) fn execute_project_read(
    root: &Path,
    tool_name: &str,
    arguments: &Map<String, Value>,
) -> Result<Value, ExecutionError> {
    match tool_name {
        "read_file_raw" => read_file(root, arguments, false),
        "read_file_range" => read_file(root, arguments, true),
        "read_file" => {
            let has_start = arguments.contains_key("start_line");
            let has_end = arguments.contains_key("end_line");
            if has_start != has_end {
                return Err(ExecutionError::pre_effect(
                    "start_line and end_line must be provided together.",
                ));
            }
            read_file(root, arguments, has_start)
        }
        "list_dir" => list_directory(root, arguments),
        "search_text" | "search_files" => search_text(root, tool_name, arguments),
        _ => Err(ExecutionError::pre_effect(
            "The requested project read tool is unavailable.",
        )),
    }
}

fn read_file(
    root: &Path,
    arguments: &Map<String, Value>,
    ranged: bool,
) -> Result<Value, ExecutionError> {
    let requested = required_project_string(arguments, "path", 4_096)?;
    let path = resolve_project_path(root, requested, true)?;
    let (bytes, content) = read_utf8_file(&path)?;
    let relative = relative_path(root, &path)?;
    let sha256 = format!("{:x}", Sha256::digest(&bytes));
    let lines = normalized_lines(&content);
    if ranged {
        let start = required_usize(arguments, "start_line")?;
        let requested_end = required_usize(arguments, "end_line")?;
        if start == 0 || requested_end == 0 || requested_end < start {
            return Err(ExecutionError::pre_effect(invalid_project_field(
                "start_line/end_line",
            )));
        }
        let end = requested_end.min(lines.len());
        let numbered = optional_bool(arguments, "with_line_numbers")?.unwrap_or(false);
        let selected = if start <= end {
            lines[start - 1..end]
                .iter()
                .enumerate()
                .map(|(index, line)| {
                    if numbered {
                        format!("{}: {line}", start + index)
                    } else {
                        (*line).to_owned()
                    }
                })
                .collect::<Vec<_>>()
                .join("\n")
        } else {
            String::new()
        };
        return Ok(json!({
            "path": relative,
            "size_bytes": bytes.len(),
            "sha256": sha256,
            "start_line": start,
            "end_line": end,
            "total_lines": lines.len(),
            "content": selected,
        }));
    }
    let mut output = json!({
        "path": relative,
        "size_bytes": bytes.len(),
        "sha256": sha256,
        "line_count": lines.len(),
        "ends_with_newline": content.ends_with('\n'),
        "content": content,
    });
    if optional_bool(arguments, "with_line_numbers")?.unwrap_or(true) {
        output["numbered_lines"] = Value::Array(
            lines
                .iter()
                .enumerate()
                .map(|(index, line)| json!({"line": index + 1, "text": line}))
                .collect(),
        );
    }
    Ok(output)
}

fn list_directory(root: &Path, arguments: &Map<String, Value>) -> Result<Value, ExecutionError> {
    let requested = optional_project_path(arguments)?.unwrap_or(".");
    let path = resolve_project_path(root, requested, false)?;
    let maximum = optional_usize(arguments, "max_entries")?
        .unwrap_or(200)
        .clamp(1, 1_000);
    let mut entries = fs::read_dir(&path)
        .map_err(|_| ExecutionError::pre_effect("The project directory is unavailable."))?
        .filter_map(Result::ok)
        .take(maximum.saturating_add(1))
        .collect::<Vec<_>>();
    entries.sort_by_key(|entry| entry.file_name());
    let truncated = entries.len() > maximum;
    let entries = entries
        .into_iter()
        .take(maximum)
        .map(|entry| {
            let metadata = entry
                .metadata()
                .map_err(|_| ExecutionError::pre_effect("A project entry is unavailable."))?;
            let entry_path = entry.path();
            Ok(json!({
                "name": entry.file_name().to_string_lossy(),
                "path": relative_path(root, &entry_path)?,
                "type": if metadata.is_dir() { "dir" } else { "file" },
                "size": metadata.len(),
                "mtime_ms": metadata.modified().ok().and_then(|time| time.duration_since(UNIX_EPOCH).ok()).map(|duration| duration.as_millis().min(i64::MAX as u128) as i64),
            }))
        })
        .collect::<Result<Vec<_>, ExecutionError>>()?;
    Ok(json!({"entries": entries, "truncated": truncated}))
}

fn search_text(
    root: &Path,
    tool_name: &str,
    arguments: &Map<String, Value>,
) -> Result<Value, ExecutionError> {
    let pattern_field = if tool_name == "search_files" {
        "query"
    } else {
        "pattern"
    };
    let pattern = required_project_string(arguments, pattern_field, 8_192)?;
    let requested = optional_project_path(arguments)?.unwrap_or(".");
    let start = resolve_project_path(root, requested, false)?;
    let maximum = optional_usize(arguments, "max_results")?
        .unwrap_or(200)
        .clamp(1, 500);
    let mut pending = vec![start];
    let mut visited = 0usize;
    let mut results = Vec::new();
    let mut truncated = false;
    while let Some(path) = pending.pop() {
        if visited >= MAXIMUM_SEARCH_ENTRIES || results.len() >= maximum {
            truncated = true;
            break;
        }
        visited += 1;
        let metadata = fs::symlink_metadata(&path)
            .map_err(|_| ExecutionError::pre_effect("A project search entry is unavailable."))?;
        if metadata.file_type().is_symlink() {
            continue;
        }
        if metadata.is_dir() {
            if path != root
                && path
                    .file_name()
                    .and_then(|name| name.to_str())
                    .is_some_and(|name| IGNORED_DIRECTORIES.contains(&name))
            {
                continue;
            }
            let mut children = fs::read_dir(&path)
                .map_err(|_| ExecutionError::pre_effect("A project directory is unavailable."))?
                .filter_map(Result::ok)
                .map(|entry| entry.path())
                .take(MAXIMUM_SEARCH_CHILDREN_PER_DIRECTORY.saturating_add(1))
                .collect::<Vec<_>>();
            if children.len() > MAXIMUM_SEARCH_CHILDREN_PER_DIRECTORY {
                children.truncate(MAXIMUM_SEARCH_CHILDREN_PER_DIRECTORY);
                truncated = true;
            }
            let remaining = MAXIMUM_SEARCH_ENTRIES.saturating_sub(visited + pending.len());
            if children.len() > remaining {
                children.truncate(remaining);
                truncated = true;
            }
            children.sort();
            children.reverse();
            pending.extend(children);
            continue;
        }
        if !metadata.is_file() || metadata.len() > MAXIMUM_READ_BYTES {
            continue;
        }
        let mut bytes = Vec::with_capacity(metadata.len() as usize);
        if fs::File::open(&path)
            .and_then(|file| file.take(MAXIMUM_READ_BYTES + 1).read_to_end(&mut bytes))
            .is_err()
            || bytes.len() as u64 > MAXIMUM_READ_BYTES
        {
            continue;
        }
        let Ok(content) = std::str::from_utf8(&bytes) else {
            continue;
        };
        for (index, line) in content.lines().enumerate() {
            if line.contains(pattern) {
                results.push(json!({
                    "path": relative_path(root, &path)?,
                    "line": index + 1,
                    "text": line.chars().take(2_000).collect::<String>(),
                }));
                if results.len() >= maximum {
                    truncated = true;
                    break;
                }
            }
        }
    }
    Ok(json!({"results": results, "truncated": truncated}))
}

fn resolve_project_path(
    root: &Path,
    requested: &str,
    require_file: bool,
) -> Result<PathBuf, ExecutionError> {
    if requested.len() > 4_096 || requested.contains('\0') || requested.trim() != requested {
        return Err(ExecutionError::pre_effect(invalid_project_field("path")));
    }
    let canonical_root = fs::canonicalize(root)
        .map_err(|_| ExecutionError::pre_effect("The project root is unavailable."))?;
    let candidate = if requested.is_empty() || requested == "." {
        canonical_root.clone()
    } else if Path::new(requested).is_absolute() {
        PathBuf::from(requested)
    } else {
        canonical_root.join(requested)
    };
    let resolved = fs::canonicalize(candidate)
        .map_err(|_| ExecutionError::pre_effect("The requested project path is unavailable."))?;
    let metadata = resolved
        .metadata()
        .map_err(|_| ExecutionError::pre_effect("The requested project path is unavailable."))?;
    if !resolved.starts_with(&canonical_root)
        || (require_file && !metadata.is_file())
        || (!require_file && !metadata.is_dir())
    {
        return Err(ExecutionError::pre_effect(
            "The requested path is outside the authorized project scope.",
        ));
    }
    Ok(resolved)
}

fn read_utf8_file(path: &Path) -> Result<(Vec<u8>, String), ExecutionError> {
    let metadata = path
        .metadata()
        .map_err(|_| ExecutionError::pre_effect("The project file is unavailable."))?;
    if !metadata.is_file() || metadata.len() > MAXIMUM_READ_BYTES {
        return Err(ExecutionError::pre_effect(
            "The project file exceeds the supported text size.",
        ));
    }
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    fs::File::open(path)
        .and_then(|file| file.take(MAXIMUM_READ_BYTES + 1).read_to_end(&mut bytes))
        .map_err(|_| ExecutionError::pre_effect("The project file is unavailable."))?;
    if bytes.len() as u64 > MAXIMUM_READ_BYTES {
        return Err(ExecutionError::pre_effect(
            "The project file exceeds the supported text size.",
        ));
    }
    let content = String::from_utf8(bytes.clone())
        .map_err(|_| ExecutionError::pre_effect("The project file is not UTF-8 text."))?;
    Ok((bytes, content))
}

fn normalized_lines(content: &str) -> Vec<&str> {
    if content.is_empty() {
        Vec::new()
    } else {
        content
            .strip_suffix('\n')
            .unwrap_or(content)
            .split('\n')
            .collect()
    }
}

fn relative_path(root: &Path, path: &Path) -> Result<String, ExecutionError> {
    let canonical_root = fs::canonicalize(root)
        .map_err(|_| ExecutionError::pre_effect("The project root is unavailable."))?;
    path.strip_prefix(canonical_root)
        .map(|relative| {
            if relative.as_os_str().is_empty() {
                ".".to_owned()
            } else {
                relative.to_string_lossy().replace('\\', "/")
            }
        })
        .map_err(|_| ExecutionError::pre_effect("The project path is outside its root."))
}

fn optional_project_path(arguments: &Map<String, Value>) -> Result<Option<&str>, ExecutionError> {
    arguments
        .get("path")
        .map(|value| {
            value
                .as_str()
                .filter(|value| value.len() <= 4_096)
                .ok_or_else(|| ExecutionError::pre_effect(invalid_project_field("path")))
        })
        .transpose()
}

fn required_project_string<'a>(
    arguments: &'a Map<String, Value>,
    field: &str,
    maximum: usize,
) -> Result<&'a str, ExecutionError> {
    arguments
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| {
            !value.is_empty()
                && value.trim() == *value
                && value.len() <= maximum
                && !value.contains('\0')
        })
        .ok_or_else(|| ExecutionError::pre_effect(invalid_project_field(field)))
}

fn required_usize(arguments: &Map<String, Value>, field: &str) -> Result<usize, ExecutionError> {
    optional_usize(arguments, field)?
        .filter(|value| *value > 0)
        .ok_or_else(|| ExecutionError::pre_effect(invalid_project_field(field)))
}

fn invalid_project_field(field: &str) -> String {
    format!("The project read field is invalid: {field}.")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn project_read_tools_are_root_scoped_and_macos_compatible() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().join("project");
        fs::create_dir_all(root.join("src")).unwrap();
        fs::write(root.join("src/main.rs"), "fn main() {\n    // needle\n}\n").unwrap();
        fs::write(directory.path().join("outside.txt"), "secret").unwrap();

        let listed =
            execute_project_read(&root, "list_dir", json!({"path": "."}).as_object().unwrap())
                .unwrap();
        assert_eq!(listed["entries"][0]["path"], "src");

        let read = execute_project_read(
            &root,
            "read_file_range",
            json!({
                "path": "src/main.rs",
                "start_line": 2,
                "end_line": 2,
                "with_line_numbers": true
            })
            .as_object()
            .unwrap(),
        )
        .unwrap();
        assert_eq!(read["content"], "2:     // needle");

        let searched = execute_project_read(
            &root,
            "search_files",
            json!({"query": "needle", "path": "."}).as_object().unwrap(),
        )
        .unwrap();
        assert_eq!(searched["results"][0]["path"], "src/main.rs");
        assert_eq!(searched["results"][0]["line"], 2);

        assert!(execute_project_read(
            &root,
            "read_file_raw",
            json!({"path": "../outside.txt"}).as_object().unwrap(),
        )
        .is_err());
    }

    #[test]
    fn project_search_skips_build_and_dependency_directories() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        fs::create_dir_all(root.join("node_modules/package")).unwrap();
        fs::create_dir_all(root.join("src")).unwrap();
        fs::write(root.join("node_modules/package/index.js"), "needle").unwrap();
        fs::write(root.join("src/index.ts"), "needle").unwrap();
        let searched = execute_project_read(
            root,
            "search_text",
            json!({"pattern": "needle"}).as_object().unwrap(),
        )
        .unwrap();
        assert_eq!(searched["results"].as_array().unwrap().len(), 1);
        assert_eq!(searched["results"][0]["path"], "src/index.ts");
    }
}
