// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use crate::repositories::project_history::{read, Lookup};
use memory_engine_sdk::{ProjectHistoryQuery, ProjectHistorySource};

#[tokio::test]
async fn project_history_searches_individual_task_and_conversation_messages() {
    let Some(pool) = pool().await else { return };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("history-tenant-{suffix}");
    let source = format!("history-source-{suffix}");
    let project = format!("project:history-{suffix}");
    let other_project = format!("project:other-{suffix}");
    let main_thread = format!("history-main-{suffix}");
    let task_thread = format!("history-task-{suffix}");
    for thread_id in [&main_thread, &task_thread] {
        crate::repositories::threads::upsert_thread(
            &pool,
            thread_id,
            UpsertThreadRequest {
                tenant_id: tenant.clone(),
                source_id: source.clone(),
                subject_id: format!("agent:{thread_id}"),
                thread_type: "client_agent".into(),
                external_thread_id: None,
                title: None,
                labels: None,
                metadata: None,
                status: None,
                created_at: None,
                updated_at: None,
                archived_at: None,
            },
        )
        .await
        .unwrap();
    }
    let mut rows = vec![
        (
            &main_thread,
            &project,
            "main_chat",
            "user",
            "设计链接已发。",
            true,
        ),
        (
            &main_thread,
            &project,
            "main_chat",
            "user",
            "导出目录与环境设置。",
            true,
        ),
        (
            &task_thread,
            &project,
            "agent_task",
            "assistant",
            "导出目录要放在哪里？",
            true,
        ),
        (
            &task_thread,
            &project,
            "agent_task",
            "user",
            "导出目录是 reports/weekly/",
            true,
        ),
        (
            &task_thread,
            &project,
            "agent_task",
            "assistant",
            "任务已结束。",
            true,
        ),
        (
            &main_thread,
            &other_project,
            "main_chat",
            "user",
            "导出目录另一个项目",
            true,
        ),
        (
            &task_thread,
            &project,
            "agent_task",
            "tool",
            "导出目录内部日志",
            true,
        ),
        (
            &task_thread,
            &project,
            "agent_task",
            "assistant",
            "导出目录已撤回",
            false,
        ),
    ];
    rows.extend((0..9).map(|_| {
        (
            &main_thread,
            &project,
            "main_chat",
            "user",
            "导出目录补充",
            true,
        )
    }));
    for (index, (thread, partition, kind, role, text, active)) in rows.into_iter().enumerate() {
        let id = format!("history-{index}-{suffix}");
        let mut metadata = json!({"thread_kind":kind,"conversation_turn_id":"my-run","run_id":"my-run",
            "conversation_id":"main-chat","owner_entity_type":"task","owner_entity_id":"task-1"});
        if index == 3 {
            metadata["project_history_kind"] = json!("ask_user");
        }
        if index == 2 {
            metadata["response_status"] = json!("tool_calls");
        }
        if index == 1 {
            metadata["ui_attachments"] = json!([{"attachment_id":"history-image","display_name":"login_v2.png","media_type":"image/png","authorized_local_ref":"private"}]);
        }
        let created = format!("2026-12-01T00:00:{index:02}Z");
        let record = EngineRecord {
            id: id.clone(),
            thread_id: thread.clone(),
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            external_record_id: None,
            role: role.into(),
            record_type: "message".into(),
            content: text.into(),
            structured_payload: None,
            metadata: Some(metadata),
            summary_status: "pending".into(),
            summary_id: None,
            summarized_at: None,
            created_at: created.clone(),
        };
        sqlx::query("INSERT INTO engine_records(id, thread_id, tenant_id, source_id, role, record_type, summary_status,
            created_at, data, project_partition_key, recall_eligible) VALUES($1,$2,$3,$4,$5,'message','pending',$6,$7,$8,$9)")
            .bind(id).bind(thread).bind(&tenant).bind(&source).bind(role).bind(timestamp(&created).unwrap())
            .bind(sqlx::types::Json(&record)).bind(partition).bind(active).execute(&pool).await.unwrap();
    }
    let search = |cursor| ProjectHistoryQuery {
        query: Some("导出目录".into()),
        message_id: None,
        offset: None,
        cursor,
    };
    let first = read(
        &pool,
        &tenant,
        &source,
        &project,
        Lookup::parse(&search(None)).unwrap(),
    )
    .await
    .unwrap();
    assert_eq!(first.messages.len(), 10);
    let second = read(
        &pool,
        &tenant,
        &source,
        &project,
        Lookup::parse(&search(first.next_cursor)).unwrap(),
    )
    .await
    .unwrap();
    assert!(second.next_cursor.is_none());
    let messages = first
        .messages
        .into_iter()
        .chain(second.messages)
        .collect::<Vec<_>>();
    assert_eq!(messages.len(), 12);
    assert_eq!(
        messages
            .iter()
            .map(|m| &m.message_id)
            .collect::<HashSet<_>>()
            .len(),
        12
    );
    assert!(messages
        .iter()
        .any(|m| m.text == "导出目录要放在哪里？" && m.source == ProjectHistorySource::Task));
    let answer = messages
        .iter()
        .find(|m| m.text.contains("reports/weekly/"))
        .unwrap();
    assert_eq!(answer.source, ProjectHistorySource::AskUser);
    assert_eq!(answer.task_id.as_deref(), Some("task-1"));
    let context = read(
        &pool,
        &tenant,
        &source,
        &project,
        Lookup::Message {
            id: &answer.message_id,
            offset: 0,
        },
    )
    .await
    .unwrap();
    assert_eq!(
        context
            .messages
            .iter()
            .map(|m| m.text.as_str())
            .collect::<Vec<_>>(),
        [
            "导出目录要放在哪里？",
            "导出目录是 reports/weekly/",
            "任务已结束。"
        ]
    );
    let denied = read(
        &pool,
        &tenant,
        &source,
        &other_project,
        Lookup::Message {
            id: &answer.message_id,
            offset: 0,
        },
    )
    .await
    .unwrap();
    assert!(denied.messages.is_empty());
    let filename = read(
        &pool,
        &tenant,
        &source,
        &project,
        Lookup::Search {
            query: "login_v2.png",
            cursor: None,
        },
    )
    .await
    .unwrap();
    assert_eq!(
        filename.messages[0].attachments[0].attachment_id,
        "history-image"
    );
    assert!(!serde_json::to_string(&filename)
        .unwrap()
        .contains("private"));
    for (other_tenant, other_source) in [
        ("unrelated-tenant", source.as_str()),
        (tenant.as_str(), "unrelated-source"),
    ] {
        let page = read(
            &pool,
            other_tenant,
            other_source,
            &project,
            Lookup::Search {
                query: "导出目录",
                cursor: None,
            },
        )
        .await
        .unwrap();
        assert!(page.messages.is_empty());
    }
}
