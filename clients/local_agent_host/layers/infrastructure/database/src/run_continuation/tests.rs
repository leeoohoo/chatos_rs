// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use crate::{IdempotentCommand, LocalAgentRunStore, PostgresClientStorage};
use chatos_local_agent_protocol::LocalAgentRunStatus;

fn historical_run() -> LocalAgentRunRecord {
    LocalAgentRunRecord {
        run_id: "run-recover-tools".into(),
        owner_user_id: "user-1".into(),
        owner_entity_type: "conversation_turn".into(),
        owner_entity_id: "turn-1".into(),
        profile_key: "task_execution".into(),
        model_config_ref: "model-1".into(),
        model_config_revision: "revision-1".into(),
        capability_policy_revision: "policy-1".into(),
        input: json!({"message":"write the plan"}),
        status: LocalAgentRunStatus::NeedsReview,
        iteration: 2,
        model_attempt: 1,
        max_iterations: 8,
        version: 4,
        claim_token: None,
        claim_until_unix_ms: None,
        next_attempt_at_unix_ms: None,
        pending_tool_batch: None,
        checkpoint: json!({"response":{"response_output_items":[{
            "type":"function_call",
            "call_id":"call-stage",
            "name":"stage_edit_batch",
            "arguments":"{}"
        }]}}),
        continuation_input: None,
        terminal_outcome: Some(json!({"error":"request exceeds budget"})),
        created_at_unix_ms: 1_000,
        updated_at_unix_ms: 2_000,
    }
}

#[test]
fn resume_is_added_without_replacing_tool_results() {
    let merged = merge_resume_guidance(
        json!({"type":"tool_results", "invocations":[{"call_id":"call-1"}]}),
        &json!({
            "type":"resume",
            "reason":"human retry",
            "input":{"message":"continue", "attachments":[]}
        }),
    )
    .expect("merge");
    assert_eq!(merged["type"], "tool_results");
    assert_eq!(merged["invocations"][0]["call_id"], "call-1");
    assert_eq!(merged["guidance"][0]["message"], "continue");
}

#[tokio::test]
async fn missing_historical_continuation_is_rebuilt_without_reexecuting_tool() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let run = historical_run();
    storage
        .create_run(
            &IdempotentCommand {
                command_id: "create-recovery-run".into(),
                request_fingerprint: "create-recovery-run".into(),
                persist_receipt: true,
            },
            &run,
            "event-created",
        )
        .await
        .expect("create run");
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
         side_effecting, status, result_json, error_text, version, claim_token, \
         claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms) VALUES('invocation-stage', $1, 'batch-stage', 'call-stage', \
         'stage_edit_batch', '{}', TRUE, 'succeeded', $2, NULL, 3, NULL, NULL, 1500, 1600)",
    )
    .bind(&run.run_id)
    .bind(r#"{"changed":true,"path":"plan.md"}"#)
    .execute(&storage.pool)
    .await
    .expect("insert completed invocation");
    let mut connection = storage.pool.acquire().await.expect("connection");
    let recovered = for_resume(
        &mut connection,
        &run,
        &json!({
            "type":"resume",
            "reason":"human_team_run_resume",
            "input":{"message":"continue from saved tool results", "attachments":[]}
        }),
    )
    .await
    .expect("recover continuation");
    assert_eq!(recovered["type"], "tool_results");
    assert_eq!(recovered["batch_id"], "batch-stage");
    assert_eq!(recovered["invocations"].as_array().map(Vec::len), Some(1));
    assert_eq!(recovered["invocations"][0]["call_id"], "call-stage");
    assert_eq!(recovered["invocations"][0]["status"], "succeeded");
    assert_eq!(
        recovered["guidance"][0]["message"],
        "continue from saved tool results"
    );
    drop(connection);
    let invocation_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_agent_tool_invocations WHERE run_id = $1")
            .bind(&run.run_id)
            .fetch_one(&storage.pool)
            .await
            .expect("count invocations");
    assert_eq!(
        invocation_count, 1,
        "recovery must not execute the tool again"
    );
}

#[tokio::test]
async fn resumed_recovered_batch_preserves_synced_memory_slots_and_guidance() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let mut run = historical_run();
    let invocations = [
        json!({"invocation_id":"inv-2","call_id":"criterion-2","result":{"accepted":true}}),
        json!({"invocation_id":"inv-3","call_id":"criterion-3","result":{"accepted":true}}),
        json!({"invocation_id":"inv-1","call_id":"criterion-4","result":{"accepted":true}}),
    ];
    run.continuation_input = Some(json!({
        "type":"tool_results",
        "batch_id":"batch-1",
        "invocations":invocations,
        "recovered_from_durable_invocations":true,
        "guidance":[{"message":"plan confirmed"}]
    }));
    let mut connection = storage.pool.acquire().await.expect("connection");
    let requested = json!({"type":"resume","input":{"message":"continue"}});
    let fresh = for_resume(&mut connection, &run, &requested)
        .await
        .expect("canonical order before a Memory write");
    assert_eq!(
        fresh["invocations"],
        json!([invocations[2], invocations[0], invocations[1]])
    );

    for (slot, invocation) in [0, 2, 1].into_iter().enumerate() {
        sqlx::query(
            "INSERT INTO local_memory_outbox(\
             record_id,tenant_id,source_id,thread_id,payload_json,status,attempt_count,version,created_at_unix_ms,updated_at_unix_ms) \
             VALUES($1,$2,'chatos','thread',$3,'synced',1,1,1000,1000)",
        )
        .bind(format!("{}:tool:batch-1:{slot}", run.run_id))
        .bind(&run.owner_user_id)
        .bind(json!({"tool_call_id":invocations[invocation]["call_id"]}).to_string())
        .execute(&mut *connection)
        .await
        .expect("persist existing slot");
    }
    let replay = for_resume(&mut connection, &run, &requested)
        .await
        .expect("restore the already written Memory order");
    assert_eq!(
        replay["invocations"],
        json!([invocations[0], invocations[2], invocations[1]])
    );
    assert_eq!(replay["guidance"][0]["message"], "plan confirmed");
    assert_eq!(replay["guidance"][1]["message"], "continue");

    run.checkpoint = json!({"response":{"response_output_items":invocations.iter()
        .map(|invocation| json!({
            "type":"function_call","name":"todo_acceptance_update","call_id":invocation["call_id"]
        })).collect::<Vec<_>>()}});
    run.terminal_outcome = Some(json!({
        "reason_code":"step_requires_review",
        "error":format!(
            "storage conflict: Memory record id was reused with different content: chatos/{}:tool:batch-1:1",
            run.run_id
        )
    }));
    drop(connection);
    storage
        .create_run(
            &IdempotentCommand {
                command_id: "create-replay-recovery".into(),
                request_fingerprint: "create-replay-recovery".into(),
                persist_receipt: true,
            },
            &run,
            "replay-created",
        )
        .await
        .expect("persist paused run");
    let mut connection = storage.pool.acquire().await.expect("connection");
    sqlx::query("UPDATE local_agent_runs SET continuation_input_json=$1, terminal_outcome_json=$2 WHERE run_id=$3")
        .bind(run.continuation_input.as_ref().unwrap().to_string())
        .bind(run.terminal_outcome.as_ref().unwrap().to_string())
        .bind(&run.run_id)
        .execute(&mut *connection).await.expect("persist interrupted continuation");
    sqlx::query("INSERT INTO local_conversations(conversation_id,owner_user_id,title,version,created_at_unix_ms,updated_at_unix_ms) VALUES ('conversation-1','user-1','Team Todo',1,1,1)")
        .execute(&mut *connection).await.expect("original conversation");
    sqlx::query(
        "INSERT INTO local_conversation_turns(turn_id,conversation_id,user_message_id,run_id,status,created_at_unix_ms,updated_at_unix_ms) \
         VALUES('turn-1','conversation-1','message-1',$1,'failed',1,1)",
    ).bind(&run.run_id).execute(&mut *connection).await.expect("failed turn");
    for invocation in &invocations {
        sqlx::query(
            "INSERT INTO local_agent_tool_invocations(invocation_id,run_id,batch_id,call_id,tool_name,arguments_json,side_effecting,status,result_json,version,created_at_unix_ms,updated_at_unix_ms) VALUES($1,$2,'batch-1',$3,'todo_acceptance_update','{}',TRUE,'succeeded',$4,1,1,1)",
        )
        .bind(invocation["invocation_id"].as_str())
        .bind(&run.run_id)
        .bind(invocation["call_id"].as_str())
        .bind(invocation["result"].to_string())
        .execute(&mut *connection).await.expect("durable tool result");
    }
    assert_eq!(
        crate::run_recovery_store::recover_expired_claims(&mut connection, "user-1", 5_000)
            .await
            .expect("auto recover confirmed replay"),
        1
    );
    assert_eq!(
        crate::run_recovery_store::recover_expired_claims(&mut connection, "user-1", 5_001)
            .await
            .expect("no duplicate recovery"),
        0
    );
    let mut recovered = PostgresClientStorage::fetch_run_on(&mut connection, &run.run_id)
        .await
        .expect("read original run")
        .expect("existing run");
    assert_eq!(recovered.status, LocalAgentRunStatus::ContinuationReady);
    bind_memory_records(&mut connection, &mut recovered)
        .await
        .expect("restore legacy identities");
    let recovered = recovered.continuation_input.unwrap();
    assert_eq!(
        recovered["legacy_memory_ids_by_call"]["criterion-4"],
        format!("{}:tool:batch-1:1", run.run_id)
    );
    assert_eq!(recovered["guidance"][0]["message"], "plan confirmed");
}

#[tokio::test]
async fn waiting_user_resume_restores_the_whole_batch_and_replaces_ask_user_output() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let mut run = historical_run();
    run.status = LocalAgentRunStatus::WaitingUser;
    run.checkpoint = json!({"response":{"response_output_items":[
        {"type":"function_call","call_id":"call-stage","name":"stage_edit_batch","arguments":"{}"},
        {"type":"function_call","call_id":"call-ask","name":"ask_user_prompt_choices","arguments":"{}"}
    ]}});
    storage
        .create_run(
            &IdempotentCommand {
                command_id: "create-waiting-user-run".into(),
                request_fingerprint: "create-waiting-user-run".into(),
                persist_receipt: true,
            },
            &run,
            "event-created",
        )
        .await
        .expect("create run");
    for (invocation_id, call_id, tool_name, result) in [
        (
            "invocation-0-stage",
            "call-stage",
            "stage_edit_batch",
            json!({"changed":true}),
        ),
        (
            "invocation-1-ask",
            "call-ask",
            "ask_user_prompt_choices",
            json!({"prompt":{"title":"Choose"}}),
        ),
    ] {
        sqlx::query(
            "INSERT INTO local_agent_tool_invocations(\
             invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
             side_effecting, status, result_json, error_text, version, claim_token, \
             claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms) VALUES($1, $2, 'batch-mixed', $3, $4, '{}', TRUE, 'succeeded', $5, NULL, 3, NULL, NULL, 1500, 1600)",
        )
        .bind(invocation_id)
        .bind(&run.run_id)
        .bind(call_id)
        .bind(tool_name)
        .bind(result.to_string())
        .execute(&storage.pool)
        .await
        .expect("insert completed invocation");
    }
    let requested = json!({
        "type":"resume",
        "reason":"ask_user_submitted",
        "input":{
            "source":"ask_user",
            "tool_call_id":"call-ask",
            "values":{"note":""},
            "selection":"yes"
        }
    });
    let mut connection = storage.pool.acquire().await.expect("connection");
    let result = for_resume(&mut connection, &run, &requested)
        .await
        .expect("rebuild interactive resume");
    assert_eq!(result["type"], "tool_results");
    assert_eq!(result["invocations"].as_array().map(Vec::len), Some(2));
    assert_eq!(result["invocations"][0]["call_id"], "call-stage");
    assert_eq!(result["invocations"][0]["result"]["changed"], true);
    assert_eq!(result["invocations"][1]["call_id"], "call-ask");
    assert_eq!(result["invocations"][1]["result"]["selection"], "yes");
    assert_eq!(result["invocations"][1]["result"]["status"], "ok");
}

#[tokio::test]
async fn waiting_plan_guidance_restores_the_saved_plan_output_before_the_message() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let mut run = historical_run();
    run.status = LocalAgentRunStatus::WaitingUser;
    run.checkpoint = json!({"response":{"response_output_items":[{
        "type":"function_call",
        "call_id":"call-plan",
        "name":"requirement_plan_save",
        "arguments":"{}"
    }]}});
    storage
        .create_run(
            &IdempotentCommand {
                command_id: "create-waiting-plan-run".into(),
                request_fingerprint: "create-waiting-plan-run".into(),
                persist_receipt: true,
            },
            &run,
            "event-created",
        )
        .await
        .expect("create run");
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
         side_effecting, status, result_json, error_text, version, claim_token, \
         claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms) VALUES('invocation-plan', $1, 'batch-plan', 'call-plan', \
         'requirement_plan_save', '{}', TRUE, 'succeeded', $2, NULL, 3, NULL, NULL, 1500, 1600)",
    )
    .bind(&run.run_id)
    .bind(r#"{"plan":{"revision":2},"requires_user_confirmation":true}"#)
    .execute(&storage.pool)
    .await
    .expect("insert completed invocation");
    let requested = json!({
        "type":"guidance",
        "guidance":[{"message":"try again", "attachments":[]}]
    });
    let mut connection = storage.pool.acquire().await.expect("connection");

    let result = for_resume(&mut connection, &run, &requested)
        .await
        .expect("rebuild plan continuation");

    assert_eq!(result["type"], "tool_results");
    assert_eq!(result["invocations"][0]["call_id"], "call-plan");
    assert_eq!(result["invocations"][0]["result"]["plan"]["revision"], 2);
    assert_eq!(result["guidance"][0]["message"], "try again");
}
