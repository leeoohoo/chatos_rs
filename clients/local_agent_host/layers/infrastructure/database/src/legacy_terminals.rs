// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, PgResultExt, PostgresClientStorage};
use chatos_local_agent_protocol::{GetRunCommand, LegacyTerminalLaunch};
use serde_json::Value;
use sha2::{Digest, Sha256};
use sqlx::Row;

/// Derive the scope from the caller's Run, never from model-provided identifiers.
/// Only completed, approved platform launches from before the registry qualify.
pub(super) async fn launches(
    store: &PostgresClientStorage,
    query: &GetRunCommand,
) -> Result<Vec<LegacyTerminalLaunch>, ClientStorageError> {
    let rows = sqlx::query(
        "WITH caller AS MATERIALIZED (
            SELECT owner_user_id, payload_field(input_json, '$.agent_direct_room_id') room,
                   payload_field(input_json, '$.agent_id') agent, payload_field(input_json, '$.project_id') project
            FROM local_agent_runs WHERE owner_user_id = $1 AND run_id = $2
              AND owner_entity_type = 'task' AND profile_key = 'task_execution'
              AND owner_entity_id LIKE 'agent-direct-task-%'
              AND payload_projection(input_json)::jsonb #> '{tool_options,enabled_builtin_kinds}' @> '[\"TerminalController\"]'
         )
         SELECT r.run_id, i.arguments_json, i.result_json, c.claimed, i.updated_at_unix_ms
         FROM caller a JOIN local_tasks t ON payload_field(t.input_json,'$.agent_direct_room_id') = a.room
            AND payload_field(t.input_json,'$.agent_id') = a.agent
            AND payload_field(t.input_json,'$.project_id') = a.project
         JOIN local_task_graphs g ON t.graph_id=g.graph_id AND g.owner_user_id=a.owner_user_id
            AND g.source_entity_type='agent_direct_message'
         JOIN local_agent_runs r ON r.owner_user_id=a.owner_user_id AND r.owner_entity_id=t.task_id
            AND r.owner_entity_type='task' AND r.profile_key='task_execution'
            AND r.status IN ('cancelled','failed','succeeded') AND r.run_id <> $2
         JOIN local_agent_tool_invocations i ON i.run_id=r.run_id
         JOIN LATERAL (
           SELECT e.created_at_unix_ms AS claimed FROM local_agent_events e
           WHERE e.run_id=i.run_id AND e.event_type='tool_invocation_claimed'
             AND payload_field(e.payload_json,'$.invocation_id')=i.invocation_id
             AND payload_field(e.payload_json,'$.worker_id')='macos-platform-tool-worker'
           ORDER BY e.cursor DESC LIMIT 1
         ) c ON c.claimed >= i.approval_decided_at_unix_ms
         WHERE i.tool_name='execute_command' AND i.execution_route='platform'
           AND i.requires_approval AND i.approval_status='approved' AND i.status='succeeded'
           AND i.updated_at_unix_ms BETWEEN c.claimed AND c.claimed+5000
           AND octet_length(i.arguments_json) <= 65536 AND octet_length(i.result_json) <= 131072
           AND payload_field(i.arguments_json,'$.background')='true'
           AND payload_kind(i.result_json,'$.lifetime') IS NULL
         ORDER BY i.insertion_order DESC LIMIT 512",
    )
    .bind(&query.owner_user_id)
    .bind(&query.run_id)
    .fetch_all(&store.pool)
    .await
    .db()?;
    let mut launches = vec![];
    for row in rows {
        let arguments: &str = row.try_get("arguments_json").db()?;
        let result: &str = row.try_get("result_json").db()?;
        if let Some(launch) = proof(
            row.try_get("run_id").db()?,
            arguments,
            result,
            row.try_get("claimed").db()?,
            row.try_get("updated_at_unix_ms").db()?,
        ) {
            launches.push(launch);
        }
    }
    Ok(launches)
}

fn proof(
    run_id: String,
    args: &str,
    receipt: &str,
    claimed_at_ms: i64,
    completed_at_ms: i64,
) -> Option<LegacyTerminalLaunch> {
    let args: Value = serde_json::from_str(args).ok()?;
    let receipt: Value = serde_json::from_str(receipt).ok()?;
    let command = args
        .get("command")
        .or_else(|| args.get("common"))?
        .as_str()?
        .trim();
    let terminal_id = receipt["terminal_id"].as_str()?;
    let path = receipt["path"].as_str()?;
    if args["background"] != true
        || args.get("service_name").is_some()
        || receipt.get("lifetime").is_some()
        || receipt["background"] != true
        || receipt["busy"] != true
        || receipt["finished_by"] != "background"
        || receipt["process_id"] != terminal_id
        || uuid::Uuid::parse_str(terminal_id).is_err()
        || receipt["common"] != command
        || command.contains('\0')
        || path.len() > 4096
        || path.is_empty()
        || path.starts_with('/')
        || path.contains('\0')
    {
        return None;
    }
    // Parse literal words without invoking a shell. Expansions, pipelines and
    // wrappers that change the actual argv cannot pass the native equality check.
    let mut words = shlex::split(command)?.into_iter();
    let mut executable = words.next()?;
    if executable == "exec" {
        executable = words.next()?;
    }
    if executable.is_empty() || executable.len() > 1024 || executable.contains('=') {
        return None;
    }
    let mut digest = Sha256::new();
    for word in words {
        digest.update(word.as_bytes());
        digest.update([0]);
    }
    Some(LegacyTerminalLaunch {
        run_id,
        terminal_id: terminal_id.into(),
        path: path.into(),
        executable,
        arguments_sha256: format!("{:x}", digest.finalize()),
        claimed_at_ms,
        completed_at_ms,
    })
}
