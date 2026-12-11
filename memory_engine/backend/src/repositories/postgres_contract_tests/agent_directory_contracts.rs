// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use crate::models::{
    EngineRecord, UpsertSubjectMemoryRequest, UpsertSubjectRequest, UpsertThreadRequest,
};

#[tokio::test]
async fn postgres_agent_directory_groups_memory_projects_and_threads() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let agent_id = format!("agent-{suffix}");
    let agent_subject = format!("agent:{agent_id}");
    let project_id = format!("project-{suffix}");
    let project_subject = format!("project:{project_id}");
    let record_project_id = format!("record-project-{suffix}");
    let record_project_subject = format!("project:{record_project_id}");
    let thread_id = format!("thread-{suffix}");

    for (subject_id, subject_type, display_name) in [
        (agent_subject.as_str(), "agent", "Contract Agent"),
        (project_subject.as_str(), "project", "Contract Project"),
        (
            record_project_subject.as_str(),
            "project",
            "Record Contract Project",
        ),
    ] {
        crate::repositories::subjects::upsert_subject(
            &pool,
            subject_id,
            UpsertSubjectRequest {
                tenant_id: tenant.clone(),
                source_id: source.clone(),
                subject_type: subject_type.to_string(),
                display_name: Some(display_name.to_string()),
                attributes: None,
                status: None,
            },
        )
        .await
        .expect("upsert identity subject");
    }

    crate::repositories::threads::upsert_thread(
        &pool,
        &thread_id,
        UpsertThreadRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            subject_id: agent_subject.clone(),
            thread_type: "agent_task".to_string(),
            external_thread_id: Some(format!("external-{suffix}")),
            title: Some("Contract task".to_string()),
            labels: Some(vec![
                "memory-schema:v2".to_string(),
                agent_subject.clone(),
                project_subject.clone(),
                "thread-kind:agent_task".to_string(),
            ]),
            metadata: None,
            status: None,
            created_at: None,
            updated_at: None,
            archived_at: None,
        },
    )
    .await
    .expect("upsert agent thread");

    crate::repositories::threads::upsert_thread(
        &pool,
        &format!("legacy-thread-{suffix}"),
        UpsertThreadRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            subject_id: format!("session:{suffix}"),
            thread_type: "approval_run".to_string(),
            external_thread_id: Some(format!("legacy-external-{suffix}")),
            title: Some("Legacy approval".to_string()),
            labels: None,
            metadata: Some(json!({
                "legacy_session_mapping": {
                    "agent_id": agent_id,
                    "project_id": project_id,
                }
            })),
            status: None,
            created_at: None,
            updated_at: None,
            archived_at: None,
        },
    )
    .await
    .expect("upsert legacy agent thread");

    let shared_thread_id = format!("shared-main-chat-{suffix}");
    crate::repositories::threads::upsert_thread(
        &pool,
        &shared_thread_id,
        UpsertThreadRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            subject_id: agent_subject.clone(),
            thread_type: "conversation".to_string(),
            external_thread_id: Some(format!("shared-main-chat-external-{suffix}")),
            title: Some("Shared main chat".to_string()),
            labels: Some(vec![
                "memory-schema:v2".to_string(),
                agent_subject.clone(),
                "thread-kind:main_chat".to_string(),
            ]),
            metadata: Some(json!({
                "agent_id": agent_id.clone(),
                "thread_kind": "main_chat",
            })),
            status: None,
            created_at: None,
            updated_at: None,
            archived_at: None,
        },
    )
    .await
    .expect("upsert shared main chat thread");

    let unscoped_thread_id = format!("unscoped-main-chat-{suffix}");
    crate::repositories::threads::upsert_thread(
        &pool,
        &unscoped_thread_id,
        UpsertThreadRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            subject_id: agent_subject.clone(),
            thread_type: "conversation".to_string(),
            external_thread_id: Some(format!("unscoped-main-chat-external-{suffix}")),
            title: Some("Older unscoped main chat".to_string()),
            labels: Some(vec![
                "memory-schema:v2".to_string(),
                agent_subject.clone(),
                "thread-kind:main_chat".to_string(),
            ]),
            metadata: Some(json!({
                "agent_id": agent_id.clone(),
                "thread_kind": "main_chat",
            })),
            status: None,
            created_at: Some("2026-01-01T00:00:00Z".to_string()),
            updated_at: Some("2026-01-01T00:00:00Z".to_string()),
            archived_at: None,
        },
    )
    .await
    .expect("upsert older unscoped main chat thread");

    let mut tx = pool
        .begin()
        .await
        .expect("begin project record transaction");
    crate::repositories::records::upsert_record_row(
        &mut tx,
        &EngineRecord {
            id: format!("record-project-message-{suffix}"),
            thread_id: shared_thread_id.clone(),
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            external_record_id: None,
            role: "user".to_string(),
            record_type: "message".to_string(),
            content: "Project-scoped main chat message".to_string(),
            structured_payload: None,
            metadata: Some(json!({
                "memory_project_id": record_project_id.clone(),
                "conversation_id": format!("conversation-record-project-{suffix}"),
            })),
            summary_status: "pending".to_string(),
            summary_id: None,
            summarized_at: None,
            created_at: chrono::Utc::now().to_rfc3339(),
        },
    )
    .await
    .expect("upsert project-scoped main chat record");
    tx.commit()
        .await
        .expect("commit project record transaction");

    let mut tx = pool
        .begin()
        .await
        .expect("begin second project transaction");
    crate::repositories::records::upsert_record_row(
        &mut tx,
        &EngineRecord {
            id: format!("project-message-{suffix}"),
            thread_id: shared_thread_id.clone(),
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            external_record_id: None,
            role: "user".to_string(),
            record_type: "message".to_string(),
            content: "Second project-scoped main chat message".to_string(),
            structured_payload: None,
            metadata: Some(json!({
                "memory_project_id": project_id.clone(),
                "conversation_id": format!("conversation-project-{suffix}"),
            })),
            summary_status: "pending".to_string(),
            summary_id: None,
            summarized_at: None,
            created_at: chrono::Utc::now().to_rfc3339(),
        },
    )
    .await
    .expect("upsert second project-scoped main chat record");
    tx.commit()
        .await
        .expect("commit second project transaction");

    let mut tx = pool.begin().await.expect("begin Task record transaction");
    crate::repositories::records::upsert_record_row(
        &mut tx,
        &EngineRecord {
            id: format!("task-message-{suffix}"),
            thread_id: thread_id.clone(),
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            external_record_id: None,
            role: "user".to_string(),
            record_type: "message".to_string(),
            content: "Independent Task message".to_string(),
            structured_payload: None,
            metadata: Some(json!({
                "memory_project_id": project_id.clone(),
                "conversation_id": format!("source-conversation-{suffix}"),
            })),
            summary_status: "pending".to_string(),
            summary_id: None,
            summarized_at: None,
            created_at: chrono::Utc::now().to_rfc3339(),
        },
    )
    .await
    .expect("upsert independent Task record");
    tx.commit().await.expect("commit Task record transaction");

    for (subject_id, memory_key, memory_type, text) in [
        (
            agent_subject.as_str(),
            "agent-memory",
            "agent_memory",
            "Agent durable memory",
        ),
        (
            project_subject.as_str(),
            "project-summary",
            "project_summary",
            "Project shared summary",
        ),
    ] {
        crate::repositories::subject_memories::insert_test_subject_memory(
            &pool,
            subject_id,
            memory_key,
            UpsertSubjectMemoryRequest {
                id: None,
                tenant_id: tenant.clone(),
                source_id: source.clone(),
                memory_type: memory_type.to_string(),
                text: text.to_string(),
                level: Some(0),
                source_digest: None,
                confidence: None,
                last_seen_at: None,
                metadata: None,
                rollup_status: None,
                rollup_memory_key: None,
                rolled_up_at: None,
                status: None,
                created_at: None,
                updated_at: None,
            },
        )
        .await
        .expect("upsert identity memory");
    }

    let agents = crate::repositories::agent_directory::list_agents(
        &pool,
        Some(&tenant),
        Some(&source),
        Some(&agent_subject),
        10,
        0,
    )
    .await
    .expect("list agent directory");
    assert_eq!(agents.len(), 1);
    assert_eq!(agents[0].agent_id, agent_id);
    assert_eq!(agents[0].display_name.as_deref(), Some("Contract Agent"));

    let agent_threads = crate::repositories::threads::list_threads(
        &pool,
        crate::repositories::threads::ListThreadsQuery {
            tenant_id: Some(&tenant),
            source_id: Some(&source),
            agent_id: Some(&agent_id),
            limit: 10,
            ..Default::default()
        },
    )
    .await
    .expect("list canonical Agent threads");
    assert_eq!(agent_threads.len(), 3);

    let projects = crate::repositories::agent_directory::list_agent_projects(
        &pool,
        &tenant,
        &source,
        &agent_subject,
    )
    .await
    .expect("list agent projects");
    assert_eq!(projects.len(), 2);
    let project = projects
        .iter()
        .find(|item| item.project_id == project_id)
        .expect("thread-scoped project");
    assert_eq!(project.project_id, project_id);
    assert_eq!(project.display_name.as_deref(), Some("Contract Project"));
    assert_eq!(project.thread_count, 2);
    assert_eq!(project.memory_count, 1);
    let record_project = projects
        .iter()
        .find(|item| item.project_id == record_project_id)
        .expect("record-scoped project");
    assert_eq!(
        record_project.display_name.as_deref(),
        Some("Record Contract Project")
    );
    assert_eq!(record_project.thread_count, 1);
    assert_eq!(record_project.memory_count, 0);

    let conversations = crate::repositories::agent_directory::list_agent_conversations(
        &pool,
        &tenant,
        &source,
        &agent_subject,
        20,
        0,
    )
    .await
    .expect("list Agent conversations");
    assert_eq!(conversations.len(), 4);
    let first_page = crate::repositories::agent_directory::list_agent_conversations(
        &pool,
        &tenant,
        &source,
        &agent_subject,
        1,
        0,
    )
    .await
    .expect("list first Agent conversation page");
    let second_page = crate::repositories::agent_directory::list_agent_conversations(
        &pool,
        &tenant,
        &source,
        &agent_subject,
        1,
        1,
    )
    .await
    .expect("list second Agent conversation page");
    assert_eq!(first_page.len(), 1);
    assert_eq!(second_page.len(), 1);
    assert!(first_page[0].project_subject_id.is_some());
    assert_eq!(
        conversations.last().map(|item| item.thread_id.as_str()),
        Some(unscoped_thread_id.as_str())
    );
    assert_eq!(
        conversations
            .last()
            .and_then(|item| item.project_subject_id.as_deref()),
        None
    );
    assert_ne!(
        (
            &first_page[0].thread_id,
            &first_page[0].project_subject_id,
            &first_page[0].conversation_id,
        ),
        (
            &second_page[0].thread_id,
            &second_page[0].project_subject_id,
            &second_page[0].conversation_id,
        )
    );
    let task = conversations
        .iter()
        .find(|item| item.thread_id == thread_id)
        .expect("independent Task thread");
    assert_eq!(
        task.project_subject_id.as_deref(),
        Some(project_subject.as_str())
    );
    assert_eq!(task.thread_kind, "agent_task");
    assert_eq!(task.record_count, 1);
    assert_eq!(task.conversation_id, None);
    let project_conversation = conversations
        .iter()
        .find(|item| {
            item.project_subject_id.as_deref() == Some(project_subject.as_str())
                && item.thread_id == shared_thread_id
        })
        .expect("project-scoped stable Agent conversation");
    assert_eq!(
        project_conversation.conversation_id.as_deref(),
        Some(format!("conversation-project-{suffix}").as_str())
    );
    assert_eq!(project_conversation.thread_kind, "main_chat");
    assert_eq!(project_conversation.record_count, 1);
    let record_project_conversation = conversations
        .iter()
        .find(|item| item.project_subject_id.as_deref() == Some(record_project_subject.as_str()))
        .expect("second project-scoped stable Agent conversation");
    assert_eq!(record_project_conversation.record_count, 1);
}

#[tokio::test]
async fn shared_agent_thread_activity_does_not_refresh_older_projects() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let agent_subject = format!("agent:shared-thread-{suffix}");
    let thread_id = format!("client-agent:{agent_subject}");
    let old_project_id = format!("old-project-{suffix}");
    let current_project_id = format!("current-project-{suffix}");
    let old_activity = "2026-01-02T03:04:05Z";
    let current_activity = "2026-02-03T04:05:06Z";

    crate::repositories::threads::upsert_thread(
        &pool,
        &thread_id,
        UpsertThreadRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            subject_id: agent_subject.clone(),
            thread_type: "conversation".to_string(),
            external_thread_id: Some(thread_id.clone()),
            title: Some("Shared Agent thread".to_string()),
            labels: Some(vec![
                "memory-schema:v2".to_string(),
                agent_subject.clone(),
                "thread-kind:main_chat".to_string(),
            ]),
            metadata: None,
            status: None,
            created_at: Some(old_activity.to_string()),
            updated_at: Some("2026-12-10T10:15:14Z".to_string()),
            archived_at: None,
        },
    )
    .await
    .expect("upsert shared Agent thread");

    let mut tx = pool.begin().await.expect("begin shared thread records");
    for (record_name, project_id, created_at) in [
        ("old", old_project_id.as_str(), old_activity),
        ("current", current_project_id.as_str(), current_activity),
        (
            "retired",
            current_project_id.as_str(),
            "2026-04-05T06:07:08Z",
        ),
    ] {
        crate::repositories::records::upsert_record_row(
            &mut tx,
            &EngineRecord {
                id: format!("record-{record_name}-{suffix}"),
                thread_id: thread_id.clone(),
                tenant_id: tenant.clone(),
                source_id: source.clone(),
                external_record_id: None,
                role: "user".to_string(),
                record_type: "message".to_string(),
                content: format!("Activity for {project_id}"),
                structured_payload: None,
                metadata: Some(json!({"memory_project_id": project_id})),
                summary_status: "pending".to_string(),
                summary_id: None,
                summarized_at: None,
                created_at: created_at.to_string(),
            },
        )
        .await
        .expect("upsert project record");
    }
    sqlx::query(
        "UPDATE engine_records SET project_partition_key=$4 WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
    )
    .bind(&tenant)
    .bind(&source)
    .bind(format!("record-current-{suffix}"))
    .bind(format!("project:{current_project_id}"))
    .execute(&mut *tx)
    .await
    .expect("persist verified project partition on the newer record");
    sqlx::query("UPDATE engine_records SET recall_eligible=false, retired_at=now() WHERE tenant_id=$1 AND source_id=$2 AND id=$3")
        .bind(&tenant)
        .bind(&source)
        .bind(format!("record-retired-{suffix}"))
        .execute(&mut *tx)
        .await
        .expect("withdraw a later record from the conversation detail");
    tx.commit().await.expect("commit shared thread records");

    let projects = crate::repositories::agent_directory::list_agent_projects(
        &pool,
        &tenant,
        &source,
        &agent_subject,
    )
    .await
    .expect("list projects from shared Agent thread");

    let old_project = projects
        .iter()
        .find(|project| project.project_id == old_project_id)
        .expect("older project");
    assert_eq!(old_project.updated_at, "2026-01-02T03:04:05+00:00");
    let current_project = projects
        .iter()
        .find(|project| project.project_id == current_project_id)
        .expect("current project");
    assert_eq!(current_project.updated_at, "2026-04-05T06:07:08+00:00");
    let conversations = crate::repositories::agent_directory::list_agent_conversations(
        &pool,
        &tenant,
        &source,
        &agent_subject,
        10,
        0,
    )
    .await
    .expect("list each project conversation in activity order");
    assert_eq!(conversations.len(), 2);
    assert_eq!(
        conversations[0].project_subject_id.as_deref(),
        Some(format!("project:{current_project_id}").as_str())
    );
    assert_eq!(conversations[0].updated_at, "2026-02-03T04:05:06+00:00");
    assert_eq!(conversations[0].record_count, 1);
    assert_eq!(
        conversations[1].project_subject_id.as_deref(),
        Some(format!("project:{old_project_id}").as_str())
    );
    assert_eq!(conversations[1].updated_at, old_project.updated_at);

    let agents = crate::repositories::agent_directory::list_agents(
        &pool,
        Some(&tenant),
        Some(&source),
        Some(&agent_subject),
        10,
        0,
    )
    .await
    .expect("list latest record activity for the Agent");
    assert_eq!(agents[0].updated_at, conversations[0].updated_at);
}

#[tokio::test]
async fn agent_communication_is_one_thread_across_message_routes_and_projects() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let agent_subject = format!("agent:team-agent-{suffix}");
    let thread_id = format!("client-agent:agent:team-agent-{suffix}");

    crate::repositories::threads::upsert_thread(
        &pool,
        &thread_id,
        UpsertThreadRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            subject_id: agent_subject.clone(),
            thread_type: "client_agent".to_string(),
            external_thread_id: Some(thread_id.clone()),
            title: None,
            labels: Some(vec![
                "memory-schema:v2".to_string(),
                agent_subject.clone(),
                "thread-kind:agent_conversation".to_string(),
            ]),
            metadata: Some(json!({"thread_kind": "agent_conversation"})),
            status: None,
            created_at: None,
            updated_at: None,
            archived_at: None,
        },
    )
    .await
    .expect("upsert Agent communication thread");

    let mut tx = pool.begin().await.expect("begin communication records");
    for (index, project_id, route) in [(1, "project-a", "private"), (2, "project-b", "group")] {
        crate::repositories::records::upsert_record_row(
            &mut tx,
            &EngineRecord {
                id: format!("communication-record-{index}-{suffix}"),
                thread_id: thread_id.clone(),
                tenant_id: tenant.clone(),
                source_id: source.clone(),
                external_record_id: None,
                role: "user".to_string(),
                record_type: "message".to_string(),
                content: format!("Message delivered through {route} tooling"),
                structured_payload: None,
                metadata: Some(json!({
                    "memory_project_id": project_id,
                    "message_route": route,
                    "thread_kind": "agent_conversation",
                })),
                summary_status: "pending".to_string(),
                summary_id: None,
                summarized_at: None,
                created_at: chrono::Utc::now().to_rfc3339(),
            },
        )
        .await
        .expect("upsert Agent communication record");
    }
    tx.commit().await.expect("commit communication records");

    let threads = crate::repositories::agent_directory::list_agent_conversations(
        &pool,
        &tenant,
        &source,
        &agent_subject,
        20,
        0,
    )
    .await
    .expect("list Agent communication thread");

    assert_eq!(threads.len(), 1);
    assert_eq!(threads[0].thread_id, thread_id);
    assert_eq!(threads[0].thread_kind, "agent_conversation");
    assert_eq!(threads[0].record_count, 2);
    assert_eq!(threads[0].project_subject_id, None);
    assert_eq!(threads[0].conversation_id, None);
}
