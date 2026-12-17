mod project_read;

use chatos_local_agent_protocol::{
    LocalAgentToolApprovalStatus, LocalAgentToolClaim, LocalAgentToolExecutionRoute,
    LocalAgentToolOutcome,
};
use project_read::execute_project_read;
use serde_json::{json, Map, Value};
use tauri::{AppHandle, Manager};

use crate::{
    host_lifecycle::HostManager,
    platform_execution_context::{
        resolve_execution_directory, resolve_platform_execution_context, resolve_terminal_command,
        resolve_terminal_path, resolve_terminal_purpose,
    },
    terminal_runtime::{ExecuteRequest, TerminalProcessStore, TerminalRuntimeError, TerminalScope},
};

use super::code_write::{CodeWriteStore, EditScope};

pub(super) async fn execute(
    app: &AppHandle,
    owner_user_id: &str,
    claim: &LocalAgentToolClaim,
    processes: &TerminalProcessStore,
    edits: &CodeWriteStore,
) -> LocalAgentToolOutcome {
    match execute_checked(app, owner_user_id, claim, processes, edits).await {
        Ok(output) => LocalAgentToolOutcome::Succeeded { output },
        Err(error) if claim.invocation.side_effecting && !error.known_pre_effect => {
            LocalAgentToolOutcome::NeedsReview {
                reason: safe_error(&error.message),
                detail: error_detail(&claim.invocation.tool_name),
            }
        }
        Err(error) => LocalAgentToolOutcome::Failed {
            error: safe_error(&error.message),
            detail: error_detail(&claim.invocation.tool_name),
        },
    }
}

async fn execute_checked(
    app: &AppHandle,
    owner_user_id: &str,
    claim: &LocalAgentToolClaim,
    processes: &TerminalProcessStore,
    edits: &CodeWriteStore,
) -> Result<Value, ExecutionError> {
    let invocation = &claim.invocation;
    if invocation.execution_route != LocalAgentToolExecutionRoute::Platform
        || !super::PLATFORM_TOOL_NAMES.contains(&invocation.tool_name.as_str())
    {
        return Err(ExecutionError::pre_effect(
            "The requested local platform tool is unavailable.",
        ));
    }
    let context = resolve_platform_execution_context(
        app,
        &app.state::<HostManager>(),
        owner_user_id,
        &invocation.run_id,
    )
    .await
    .map_err(|_| ExecutionError::pre_effect("The local platform tool Run context is invalid."))?;
    let project_read = is_project_read_tool(&invocation.tool_name);
    let project_write = is_project_write_tool(&invocation.tool_name);
    if (project_read && !context.authorization.allows_project_read())
        || (project_write && !context.authorization.allows_project_write())
        || (!project_read && !project_write && !context.authorization.allows_terminal())
    {
        return Err(ExecutionError::pre_effect(
            "This Task did not select the requested capability.",
        ));
    }
    if matches!(invocation.tool_name.as_str(), "commit_edit_session")
        && (!invocation.requires_approval
            || invocation.approval_status != LocalAgentToolApprovalStatus::Approved)
    {
        return Err(ExecutionError::pre_effect(
            "The staged project edit requires approval before commit.",
        ));
    }
    if matches!(
        invocation.tool_name.as_str(),
        "execute_command" | "process_write" | "process_kill"
    ) && (!invocation.requires_approval
        || invocation.approval_status != LocalAgentToolApprovalStatus::Approved)
    {
        return Err(ExecutionError::pre_effect(
            "The local terminal change requires approval before execution.",
        ));
    }
    let arguments = invocation
        .arguments
        .as_object()
        .ok_or_else(|| ExecutionError::pre_effect("The local platform arguments are invalid."))?;
    if project_read
        && matches!(
            invocation.tool_name.as_str(),
            "project_git_snapshot" | "project_git_diff"
        )
    {
        if invocation.tool_name == "project_git_snapshot" {
            if !arguments.is_empty() {
                return Err(ExecutionError::pre_effect(
                    "The Git snapshot arguments are invalid.",
                ));
            }
            return crate::project_git::read_only_snapshot_for_task(&context.execution_root)
                .await
                .map_err(|_| {
                    ExecutionError::pre_effect("The read-only Git snapshot is unavailable.")
                });
        }
        if arguments.len() != 2 {
            return Err(ExecutionError::pre_effect(
                "The Git diff arguments are invalid.",
            ));
        }
        let path = git_diff_path(arguments)?;
        let staged = optional_bool(arguments, "staged")?
            .ok_or_else(|| ExecutionError::pre_effect(invalid_field("staged")))?;
        return crate::project_git::read_only_diff_for_task(
            &context.execution_root,
            path.to_owned(),
            staged,
        )
        .await
        .map_err(|_| ExecutionError::pre_effect("The requested Git change is unavailable."));
    }
    if project_read {
        let scope = EditScope {
            owner_user_id: owner_user_id.to_owned(),
            workspace_scope_id: context.workspace_scope_id.clone(),
            conversation_id: context.conversation_id.clone(),
            run_id: invocation.run_id.clone(),
        };
        let root = context.execution_root;
        let tool_name = invocation.tool_name.clone();
        let arguments = arguments.clone();
        let output = tauri::async_runtime::spawn_blocking(move || {
            execute_project_read(&root, &tool_name, &arguments)
        })
        .await
        .map_err(|_| ExecutionError::pre_effect("The project read task exited unexpectedly."))??;
        edits.record_project_read(&scope);
        return Ok(output);
    }
    if project_write {
        let scope = EditScope {
            owner_user_id: owner_user_id.to_owned(),
            workspace_scope_id: context.workspace_scope_id,
            conversation_id: context.conversation_id,
            run_id: invocation.run_id.clone(),
        };
        let root = context.execution_root;
        let owned_paths = context.authorization.owned_paths().to_vec();
        let tool_name = invocation.tool_name.clone();
        let arguments = arguments.clone();
        let edits = edits.clone();
        return tauri::async_runtime::spawn_blocking(move || {
            edits
                .call(&tool_name, &arguments, scope, &root, &owned_paths)
                .map_err(|error| ExecutionError {
                    message: error.message,
                    known_pre_effect: error.known_pre_effect,
                })
        })
        .await
        .map_err(|_| ExecutionError::pre_effect("The project edit task exited unexpectedly."))?;
    }
    let scope = TerminalScope {
        run_id: invocation.run_id.clone(),
        workspace_scope_id: context.workspace_scope_id,
        project_root: context.execution_root.clone(),
    };
    match invocation.tool_name.as_str() {
        "execute_command" => {
            let command = resolve_terminal_command(arguments)
                .ok_or_else(|| ExecutionError::pre_effect(invalid_field("command")))?;
            resolve_terminal_purpose(arguments)
                .ok_or_else(|| ExecutionError::pre_effect(invalid_field("purpose")))?;
            let cwd = resolve_execution_directory(
                &context.execution_root,
                resolve_terminal_path(arguments),
            )
            .map_err(ExecutionError::pre_effect)?;
            let background = optional_bool(arguments, "background")?.unwrap_or(false);
            let timeout_ms = command_timeout(arguments)?;
            #[cfg(windows)]
            {
                let app_data_directory = app.path().app_data_dir().map_err(|_| {
                    ExecutionError::pre_effect("The Windows sandbox data directory is unavailable.")
                })?;
                processes
                    .ensure_sandbox(&app_data_directory)
                    .await
                    .map_err(ExecutionError::pre_effect)?;
            }
            processes
                .execute(
                    &scope,
                    ExecuteRequest {
                        command: command.to_owned(),
                        cwd,
                        background,
                        timeout_ms,
                    },
                )
                .await
                .map_err(ExecutionError::from)
        }
        "process_poll" => {
            let id = required_string(arguments, "terminal_id")?;
            processes
                .poll(
                    &scope,
                    id,
                    optional_u64(arguments, "offset")?,
                    optional_usize(arguments, "limit")?.unwrap_or(80),
                )
                .await
                .map_err(ExecutionError::from)
        }
        "process_log" => {
            let id = required_string(arguments, "terminal_id")?;
            processes
                .log(
                    &scope,
                    id,
                    optional_u64(arguments, "offset")?,
                    optional_usize(arguments, "limit")?.unwrap_or(200),
                )
                .await
                .map_err(ExecutionError::from)
        }
        "process_wait" => {
            let id = required_string(arguments, "terminal_id")?;
            processes
                .wait(&scope, id, wait_timeout(arguments)?.unwrap_or(30_000))
                .await
                .map_err(ExecutionError::from)
        }
        "process_write" => {
            let id = required_string(arguments, "terminal_id")?;
            let data = arguments
                .get("data")
                .and_then(Value::as_str)
                .ok_or_else(|| ExecutionError::pre_effect(invalid_field("data")))?;
            let submit = optional_bool(arguments, "submit")?.unwrap_or(false);
            processes
                .write(&scope, id, data, submit)
                .await
                .map_err(ExecutionError::from)
        }
        "process_kill" => {
            let id = required_string(arguments, "terminal_id")?;
            processes
                .kill(&scope, id)
                .await
                .map_err(ExecutionError::from)
        }
        _ => Err(ExecutionError::pre_effect(
            "The requested local platform tool is unavailable.",
        )),
    }
}

const PROJECT_READ_TOOL_NAMES: [&str; 8] = [
    "project_git_snapshot",
    "project_git_diff",
    "read_file_raw",
    "read_file_range",
    "list_dir",
    "search_text",
    "read_file",
    "search_files",
];
const PROJECT_WRITE_TOOL_NAMES: [&str; 4] = [
    "open_edit_session",
    "stage_edit_batch",
    "commit_edit_session",
    "abort_edit_session",
];

fn is_project_read_tool(name: &str) -> bool {
    PROJECT_READ_TOOL_NAMES.contains(&name)
}

fn is_project_write_tool(name: &str) -> bool {
    PROJECT_WRITE_TOOL_NAMES.contains(&name)
}

// Git paths can be much longer than terminal IDs and must match status exactly.
fn git_diff_path(arguments: &Map<String, Value>) -> Result<&str, ExecutionError> {
    arguments
        .get("path")
        .and_then(Value::as_str)
        .filter(|path| {
            !path.is_empty() && path.len() <= crate::project_git::MAXIMUM_PORTABLE_PATH_BYTES
        })
        .ok_or_else(|| ExecutionError::pre_effect(invalid_field("path")))
}

fn command_timeout(arguments: &Map<String, Value>) -> Result<Option<u64>, ExecutionError> {
    if let Some(value) = optional_u64(arguments, "timeout_ms")? {
        return Ok(Some(value));
    }
    Ok(optional_u64(arguments, "timeout")?.map(|seconds| seconds.saturating_mul(1_000)))
}

fn wait_timeout(arguments: &Map<String, Value>) -> Result<Option<u64>, ExecutionError> {
    command_timeout(arguments)
}

fn required_string<'a>(
    arguments: &'a Map<String, Value>,
    field: &str,
) -> Result<&'a str, ExecutionError> {
    arguments
        .get(field)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty() && value.len() <= 160)
        .ok_or_else(|| ExecutionError::pre_effect(invalid_field(field)))
}

fn optional_bool(
    arguments: &Map<String, Value>,
    field: &str,
) -> Result<Option<bool>, ExecutionError> {
    arguments
        .get(field)
        .map(|value| {
            value
                .as_bool()
                .ok_or_else(|| ExecutionError::pre_effect(invalid_field(field)))
        })
        .transpose()
}

fn optional_u64(
    arguments: &Map<String, Value>,
    field: &str,
) -> Result<Option<u64>, ExecutionError> {
    arguments
        .get(field)
        .map(|value| {
            value
                .as_u64()
                .ok_or_else(|| ExecutionError::pre_effect(invalid_field(field)))
        })
        .transpose()
}

fn optional_usize(
    arguments: &Map<String, Value>,
    field: &str,
) -> Result<Option<usize>, ExecutionError> {
    optional_u64(arguments, field)
        .map(|value| value.map(|number| usize::try_from(number).unwrap_or(usize::MAX)))
}

fn invalid_field(field: &str) -> String {
    format!("The local terminal field is invalid: {field}.")
}

fn error_detail(tool_name: &str) -> Value {
    json!({
        "tool_name": tool_name,
        "phase": "windows_terminal_execution"
    })
}

fn safe_error(error: &str) -> String {
    let lowered = error.to_ascii_lowercase();
    if [
        "authorization",
        "api_key",
        "apikey",
        "access_token",
        "password",
    ]
    .iter()
    .any(|needle| lowered.contains(needle))
    {
        "Local terminal execution failed; sensitive details were hidden.".into()
    } else {
        error.chars().take(1_000).collect()
    }
}

#[derive(Debug)]
struct ExecutionError {
    message: String,
    known_pre_effect: bool,
}

impl ExecutionError {
    fn pre_effect(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            known_pre_effect: true,
        }
    }
}

impl From<TerminalRuntimeError> for ExecutionError {
    fn from(error: TerminalRuntimeError) -> Self {
        Self {
            message: error.message,
            known_pre_effect: error.known_pre_effect,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn git_diff_paths_use_the_project_limit_without_trimming() {
        let long_path = format!("{}file.txt", "nested/".repeat(30));
        for path in [long_path.as_str(), " leading-space.txt"] {
            let arguments = json!({"path": path});
            assert_eq!(git_diff_path(arguments.as_object().unwrap()).unwrap(), path);
        }
        let oversized =
            json!({"path": "x".repeat(crate::project_git::MAXIMUM_PORTABLE_PATH_BYTES + 1)});
        assert!(git_diff_path(oversized.as_object().unwrap()).is_err());
    }
}
