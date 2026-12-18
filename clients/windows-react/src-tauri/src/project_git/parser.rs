use super::{
    invalid_change, invalid_git_output, ProjectGitBranch, ProjectGitChange, ProjectGitChangeKind,
    ProjectGitCommit, MAXIMUM_METADATA_FIELD_BYTES, MAXIMUM_PORTABLE_PATH_BYTES,
    MAXIMUM_REMOTE_URL_BYTES,
};
use std::path::{Component, Path};

pub(super) fn parse_changes(bytes: Vec<u8>) -> Result<Vec<ProjectGitChange>, String> {
    let tokens = bytes
        .split(|byte| *byte == 0)
        .filter(|token| !token.is_empty())
        .collect::<Vec<_>>();
    let mut changes = Vec::new();
    let mut index = 0;
    while index < tokens.len() {
        let token = tokens[index];
        if token.len() < 4 || token[2] != b' ' {
            return Err(invalid_git_output());
        }
        let index_status = status_character(token[0])?;
        let work_tree_status = status_character(token[1])?;
        let path = parse_portable_path(&token[3..])?;
        let original_path = if matches!(index_status.as_str(), "R" | "C")
            || matches!(work_tree_status.as_str(), "R" | "C")
        {
            index += 1;
            Some(parse_portable_path(
                tokens.get(index).ok_or_else(invalid_git_output)?,
            )?)
        } else {
            None
        };
        let has_staged_changes = index_status != " " && index_status != "?";
        let has_working_tree_changes =
            work_tree_status != " " || index_status == "?" && work_tree_status == "?";
        changes.push(ProjectGitChange {
            path,
            original_path,
            kind: change_kind(&index_status, &work_tree_status),
            index_status,
            work_tree_status,
            has_staged_changes,
            has_working_tree_changes,
        });
        index += 1;
    }
    changes.sort_by(|left, right| {
        let left_conflict = left.kind == ProjectGitChangeKind::Conflicted;
        let right_conflict = right.kind == ProjectGitChangeKind::Conflicted;
        right_conflict
            .cmp(&left_conflict)
            .then(left.path.cmp(&right.path))
    });
    Ok(changes)
}

pub(super) fn parse_branches(bytes: Vec<u8>) -> Result<Vec<ProjectGitBranch>, String> {
    let value = output_text(bytes)?;
    value
        .lines()
        .filter(|line| !line.is_empty())
        .map(|line| {
            let fields = line.split('\0').collect::<Vec<_>>();
            if fields.len() != 3 || fields[0].is_empty() {
                return Err(invalid_git_output());
            }
            fields
                .iter()
                .try_for_each(|field| validate_safe_field(field, MAXIMUM_METADATA_FIELD_BYTES))?;
            Ok(ProjectGitBranch {
                name: fields[0].to_owned(),
                is_current: fields[1] == "*",
                upstream: (!fields[2].is_empty()).then(|| fields[2].to_owned()),
            })
        })
        .collect()
}

pub(super) fn parse_commits(bytes: Vec<u8>) -> Result<Vec<ProjectGitCommit>, String> {
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    let fields = bytes.split(|byte| *byte == 0).collect::<Vec<_>>();
    if fields.len() % 7 != 0 {
        return Err(invalid_git_output());
    }
    fields
        .chunks_exact(7)
        .map(|fields| {
            let values = fields
                .iter()
                .map(|field| String::from_utf8(field.to_vec()).map_err(|_| invalid_git_output()))
                .collect::<Result<Vec<_>, _>>()?;
            values
                .iter()
                .try_for_each(|value| validate_safe_field(value, MAXIMUM_METADATA_FIELD_BYTES))?;
            if !valid_object_id(&values[0])
                || !valid_object_id(&values[1])
                || values[2]
                    .split_whitespace()
                    .any(|parent| !valid_object_id(parent))
            {
                return Err(invalid_git_output());
            }
            Ok(ProjectGitCommit {
                id: values[0].clone(),
                short_id: values[1].clone(),
                parent_ids: values[2].split_whitespace().map(str::to_owned).collect(),
                author: values[3].clone(),
                authored_at: (!values[4].is_empty()).then(|| values[4].clone()),
                decorations: values[5]
                    .split(',')
                    .map(str::trim)
                    .filter(|value| !value.is_empty())
                    .map(str::to_owned)
                    .collect(),
                subject: values[6].clone(),
            })
        })
        .collect()
}

fn status_character(byte: u8) -> Result<String, String> {
    const ALLOWED: &[u8] = b" MADRCUT?!";
    if ALLOWED.contains(&byte) {
        Ok(char::from(byte).to_string())
    } else {
        Err(invalid_git_output())
    }
}

fn change_kind(index: &str, work_tree: &str) -> ProjectGitChangeKind {
    match format!("{index}{work_tree}").as_str() {
        "DD" | "AU" | "UD" | "UA" | "DU" | "AA" | "UU" => ProjectGitChangeKind::Conflicted,
        "??" => ProjectGitChangeKind::Untracked,
        _ if index == "D" || work_tree == "D" => ProjectGitChangeKind::Deleted,
        _ if index == "R" || work_tree == "R" => ProjectGitChangeKind::Renamed,
        _ if index == "C" || work_tree == "C" => ProjectGitChangeKind::Copied,
        _ if index == "A" || work_tree == "A" => ProjectGitChangeKind::Added,
        _ if index == "T" || work_tree == "T" => ProjectGitChangeKind::TypeChanged,
        _ => ProjectGitChangeKind::Modified,
    }
}

fn parse_portable_path(bytes: &[u8]) -> Result<String, String> {
    let value = String::from_utf8(bytes.to_vec()).map_err(|_| invalid_git_output())?;
    normalized_relative_path(&value).map_err(|_| invalid_git_output())
}

pub(super) fn normalized_relative_path(value: &str) -> Result<String, String> {
    let path = Path::new(value);
    if value.is_empty()
        || value.len() > MAXIMUM_PORTABLE_PATH_BYTES
        || value.trim() != value
        || value.contains('\\')
        || value.contains(':')
        || value.chars().any(char::is_control)
        || path.is_absolute()
        || !path
            .components()
            .all(|component| matches!(component, Component::Normal(_)))
    {
        Err(invalid_change())
    } else {
        Ok(value.to_owned())
    }
}

pub(super) fn optional_safe_line(bytes: Vec<u8>, maximum: usize) -> Result<Option<String>, String> {
    let value = output_text(bytes)?;
    let value = value.trim_end_matches(['\r', '\n']);
    validate_safe_field(value, maximum)?;
    Ok((!value.is_empty()).then(|| value.to_owned()))
}

pub(super) fn output_text(bytes: Vec<u8>) -> Result<String, String> {
    String::from_utf8(bytes).map_err(|_| invalid_git_output())
}

pub(super) fn validate_safe_field(value: &str, maximum: usize) -> Result<(), String> {
    if value.len() > maximum || value.chars().any(char::is_control) {
        Err(invalid_git_output())
    } else {
        Ok(())
    }
}

pub(super) fn valid_object_id(value: &str) -> bool {
    (7..=64).contains(&value.len()) && value.bytes().all(|byte| byte.is_ascii_hexdigit())
}

pub(super) fn sanitize_remote_url(value: &str) -> (String, bool) {
    if value.is_empty() {
        return (String::new(), false);
    }
    if value.len() > MAXIMUM_REMOTE_URL_BYTES || value.chars().any(char::is_control) {
        return ("[远端地址已隐藏]".into(), true);
    }
    let without_suffix = value
        .split_once(['?', '#'])
        .map(|(prefix, _)| prefix)
        .unwrap_or(value);
    if let Some((scheme, remainder)) = without_suffix.split_once("://") {
        if scheme.eq_ignore_ascii_case("file") {
            return ("[本地远端地址已隐藏]".into(), true);
        }
        let authority_end = remainder.find('/').unwrap_or(remainder.len());
        let authority = &remainder[..authority_end];
        let host = authority
            .rsplit_once('@')
            .map(|(_, host)| host)
            .unwrap_or(authority);
        let sanitized = format!("{scheme}://{host}{}", &remainder[authority_end..]);
        let was_redacted = sanitized != value;
        return (sanitized, was_redacted);
    }
    if let Some((userinfo, location)) = without_suffix.split_once('@') {
        if let Some((user, _)) = userinfo.split_once(':') {
            if !user.is_empty() {
                return (format!("{user}@{location}"), true);
            }
            return (location.to_owned(), true);
        }
    }
    if Path::new(without_suffix).is_absolute()
        || without_suffix.starts_with('/')
        || without_suffix.starts_with('~')
        || without_suffix.starts_with('\\')
        || without_suffix
            .as_bytes()
            .get(1)
            .is_some_and(|value| *value == b':')
    {
        return ("[本地远端地址已隐藏]".into(), true);
    }
    (without_suffix.to_owned(), without_suffix != value)
}
