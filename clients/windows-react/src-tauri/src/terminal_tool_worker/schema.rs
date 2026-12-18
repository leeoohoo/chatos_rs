use serde_json::{json, Value};

const MINIMUM_FOREGROUND_TIMEOUT_MS: u64 = 1_000;
const MAXIMUM_FOREGROUND_TIMEOUT_MS: u64 = 15 * 60 * 1_000;
const MAXIMUM_WAIT_MS: u64 = 2 * 60 * 60 * 1_000;
const MAXIMUM_PURPOSE_CHARACTERS: u64 = 500;

pub(crate) fn terminal_tool_schemas() -> Vec<Value> {
    vec![
        function(
            "execute_command",
            "在当前项目中执行 command 指定的完整 shell 命令。purpose 必须用面向用户的自然语言说明本次运行目的，供审批界面优先展示；不要在 purpose 中重复粘贴命令。前台默认最多等待 300 秒；长时间运行的命令应使用 background=true，再通过 process_poll 或 process_wait 跟踪。",
            json!({
                "path": {"type": "string"},
                "purpose": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": MAXIMUM_PURPOSE_CHARACTERS,
                    "description": "向用户说明为什么需要运行这条命令，以及预期得到什么结果。使用简短自然语言，不要复制 shell 命令。"
                },
                "command": {
                    "type": "string",
                    "minLength": 1,
                    "description": "要实际执行的完整 shell 命令或脚本正文；不要填写自然语言摘要。"
                },
                "background": {"type": "boolean", "default": false},
                "timeout_ms": integer(MINIMUM_FOREGROUND_TIMEOUT_MS, MAXIMUM_FOREGROUND_TIMEOUT_MS),
                "timeout": integer(
                    MINIMUM_FOREGROUND_TIMEOUT_MS / 1_000,
                    MAXIMUM_FOREGROUND_TIMEOUT_MS / 1_000
                )
            }),
            &["purpose", "command"],
        ),
        function(
            "process_poll",
            "轮询命令进程的状态和增量日志。",
            process_read_properties(80),
            &["terminal_id"],
        ),
        function(
            "process_log",
            "分页读取命令进程日志。",
            process_read_properties(200),
            &["terminal_id"],
        ),
        function(
            "process_wait",
            "等待命令进程结束或等待超时。",
            json!({
                "terminal_id": {"type": "string"},
                "timeout_ms": integer(1_000, MAXIMUM_WAIT_MS),
                "timeout": integer(1, MAXIMUM_WAIT_MS / 1_000)
            }),
            &["terminal_id"],
        ),
        function(
            "process_write",
            "向命令进程写入标准输入。",
            json!({
                "terminal_id": {"type": "string"},
                "data": {"type": "string"},
                "submit": {"type": "boolean", "default": false}
            }),
            &["terminal_id", "data"],
        ),
        function(
            "process_kill",
            "终止命令进程。",
            json!({"terminal_id": {"type": "string"}}),
            &["terminal_id"],
        ),
    ]
}

pub(crate) fn project_read_tool_schemas() -> Vec<Value> {
    vec![
        function(
            "project_git_snapshot",
            "读取当前项目的受限 Git 快照，包括 HEAD、最近本地提交、分支、upstream、脱敏远端和工作区变更。不会访问网络或修改仓库。",
            json!({}),
            &[],
        ),
        function(
            "project_git_diff",
            "读取当前 Git 快照中一个变更文件的受限 diff。path 必须精确来自 project_git_snapshot；不接受任意 Git 参数、ref 或命令。",
            json!({
                "path": {"type": "string", "minLength": 1, "maxLength": crate::project_git::MAXIMUM_PORTABLE_PATH_BYTES},
                "staged": {"type": "boolean"}
            }),
            &["path", "staged"],
        ),
        function(
            "read_file_raw",
            "读取当前项目中的 UTF-8 文本文件。",
            json!({
                "path": {"type": "string"},
                "with_line_numbers": {"type": "boolean", "default": true}
            }),
            &["path"],
        ),
        function(
            "read_file_range",
            "按 1-based 行号读取当前项目中的文本片段。",
            json!({
                "path": {"type": "string"},
                "start_line": {"type": "integer", "minimum": 1},
                "end_line": {"type": "integer", "minimum": 1},
                "with_line_numbers": {"type": "boolean", "default": false}
            }),
            &["path", "start_line", "end_line"],
        ),
        function(
            "list_dir",
            "列出当前项目中的目录内容。path 省略、为空或为 . 时表示项目根目录。",
            json!({
                "path": {"type": "string"},
                "max_entries": {"type": "integer", "minimum": 1, "maximum": 1_000}
            }),
            &[],
        ),
        function(
            "search_text",
            "在当前项目中递归搜索固定文本。",
            json!({
                "pattern": {"type": "string", "minLength": 1},
                "path": {"type": "string"},
                "max_results": {"type": "integer", "minimum": 1, "maximum": 500}
            }),
            &["pattern"],
        ),
        function(
            "read_file",
            "read_file_raw/read_file_range 的兼容别名。",
            json!({
                "path": {"type": "string"},
                "start_line": {"type": "integer", "minimum": 1},
                "end_line": {"type": "integer", "minimum": 1},
                "with_line_numbers": {"type": "boolean", "default": true}
            }),
            &["path"],
        ),
        function(
            "search_files",
            "search_text 的兼容别名，query 会映射为固定文本 pattern。",
            json!({
                "query": {"type": "string", "minLength": 1},
                "path": {"type": "string"},
                "max_results": {"type": "integer", "minimum": 1, "maximum": 500}
            }),
            &["query"],
        ),
    ]
}

pub(crate) fn project_write_tool_schemas() -> Vec<Value> {
    vec![
        function(
            "open_edit_session",
            "打开项目文件编辑会话。所有修改只暂存在内存中，commit_edit_session 获得审批前不会写入项目。",
            json!({
                "purpose": {"type": "string", "maxLength": 8_000},
                "fresh": {"type": "boolean", "default": false}
            }),
            &[],
        ),
        function(
            "stage_edit_batch",
            "向编辑会话暂存一组有序修改。首次修改目标时必须传入最近一次读取返回的 expected_sha256；新文件传 null。",
            json!({
                "session_id": {"type": "string", "minLength": 1},
                "operations": {
                    "type": "array",
                    "minItems": 1,
                    "maxItems": 200,
                    "items": {
                        "type": "object",
                        "properties": {
                            "kind": {"type": "string", "enum": ["write", "replace_text", "append", "delete"]},
                            "path": {"type": "string", "minLength": 1, "maxLength": 4_096},
                            "content": {"type": "string"},
                            "old_text": {"type": "string"},
                            "new_text": {"type": "string"},
                            "start_line": {"type": "integer", "minimum": 1},
                            "end_line": {"type": "integer", "minimum": 1},
                            "before_context": {"type": "string"},
                            "after_context": {"type": "string"},
                            "expected_matches": {"type": "integer", "minimum": 1},
                            "expected_sha256": {
                                "type": ["string", "null"],
                                "pattern": "^[0-9a-f]{64}$"
                            }
                        },
                        "required": ["kind", "path"],
                        "additionalProperties": false
                    }
                }
            }),
            &["session_id", "operations"],
        ),
        function(
            "commit_edit_session",
            "重新校验读取基线并在用户审批后提交整批暂存修改。提交冲突不会覆盖外部改动。",
            json!({"session_id": {"type": "string", "minLength": 1}}),
            &["session_id"],
        ),
        function(
            "abort_edit_session",
            "放弃编辑会话中的全部内存暂存修改，不写入项目。",
            json!({"session_id": {"type": "string", "minLength": 1}}),
            &["session_id"],
        ),
    ]
}

fn process_read_properties(default_limit: u64) -> Value {
    json!({
        "terminal_id": {"type": "string"},
        "offset": {"type": "integer", "minimum": 0},
        "limit": {
            "type": "integer",
            "minimum": 1,
            "maximum": 200,
            "default": default_limit
        }
    })
}

fn integer(minimum: u64, maximum: u64) -> Value {
    json!({
        "type": "integer",
        "minimum": minimum,
        "maximum": maximum
    })
}

fn function(name: &str, description: &str, properties: Value, required: &[&str]) -> Value {
    json!({
        "type": "function",
        "name": name,
        "description": description,
        "parameters": {
            "type": "object",
            "properties": properties,
            "required": required,
            "additionalProperties": false
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;

    #[test]
    fn publishes_only_the_six_macos_task_terminal_tools() {
        let schemas = terminal_tool_schemas();
        let names = schemas
            .iter()
            .filter_map(|schema| schema.get("name").and_then(Value::as_str))
            .collect::<BTreeSet<_>>();
        assert_eq!(
            names,
            BTreeSet::from([
                "execute_command",
                "process_kill",
                "process_log",
                "process_poll",
                "process_wait",
                "process_write",
            ])
        );
        assert!(schemas.iter().all(|schema| {
            schema.pointer("/parameters/additionalProperties") == Some(&Value::Bool(false))
        }));
    }

    #[test]
    fn command_and_wait_bounds_match_the_macos_catalog() {
        let schemas = terminal_tool_schemas();
        let command = schema(&schemas, "execute_command");
        assert_eq!(
            command.pointer("/parameters/properties/purpose/maxLength"),
            Some(&json!(500))
        );
        assert_eq!(
            command.pointer("/parameters/properties/timeout_ms/maximum"),
            Some(&json!(900_000))
        );
        let wait = schema(&schemas, "process_wait");
        assert_eq!(
            wait.pointer("/parameters/properties/timeout_ms/maximum"),
            Some(&json!(7_200_000))
        );
    }

    #[test]
    fn project_read_catalog_matches_the_macos_compatibility_surface() {
        let names = project_read_tool_schemas()
            .into_iter()
            .filter_map(|schema| {
                schema
                    .get("name")
                    .and_then(Value::as_str)
                    .map(str::to_owned)
            })
            .collect::<BTreeSet<_>>();
        assert_eq!(
            names,
            BTreeSet::from([
                "list_dir".to_owned(),
                "project_git_diff".to_owned(),
                "project_git_snapshot".to_owned(),
                "read_file".to_owned(),
                "read_file_range".to_owned(),
                "read_file_raw".to_owned(),
                "search_files".to_owned(),
                "search_text".to_owned(),
            ])
        );
    }

    #[test]
    fn project_write_catalog_matches_the_macos_transaction_surface() {
        let names = project_write_tool_schemas()
            .into_iter()
            .filter_map(|schema| {
                schema
                    .get("name")
                    .and_then(Value::as_str)
                    .map(str::to_owned)
            })
            .collect::<BTreeSet<_>>();
        assert_eq!(
            names,
            BTreeSet::from([
                "abort_edit_session".to_owned(),
                "commit_edit_session".to_owned(),
                "open_edit_session".to_owned(),
                "stage_edit_batch".to_owned(),
            ])
        );
    }

    fn schema<'a>(schemas: &'a [Value], name: &str) -> &'a Value {
        schemas
            .iter()
            .find(|schema| schema.get("name") == Some(&Value::String(name.into())))
            .expect("terminal schema")
    }
}
