// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use crate::models::EngineCompactTurn;

#[tokio::test]
async fn compact_turn_pages_are_isolated_by_conversation() {
    let Some(pool) = pool().await else {
        return;
    };
    let suffix = Uuid::new_v4().to_string();
    let tenant = format!("tenant-{suffix}");
    let source = format!("source-{suffix}");
    let thread_id = format!("thread-{suffix}");
    crate::repositories::threads::upsert_thread(
        &pool,
        &thread_id,
        UpsertThreadRequest {
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            subject_id: format!("subject-{suffix}"),
            thread_type: "main_chat".to_string(),
            external_thread_id: None,
            title: Some("compact turn conversation filter".to_string()),
            labels: None,
            metadata: None,
            status: None,
            created_at: None,
            updated_at: None,
            archived_at: None,
        },
    )
    .await
    .expect("upsert thread");

    for (index, conversation_id) in ["conversation-a", "conversation-b", "conversation-a"]
        .into_iter()
        .enumerate()
    {
        let turn_id = format!("turn-{index}-{suffix}");
        let user_record_id = format!("user-{index}-{suffix}");
        let created_at = format!("2026-11-07T00:00:0{index}Z");
        let user_record = EngineRecord {
            id: user_record_id.clone(),
            thread_id: thread_id.clone(),
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            external_record_id: None,
            role: "user".to_string(),
            record_type: "message".to_string(),
            content: format!("request {index}"),
            structured_payload: None,
            metadata: Some(json!({
                "conversation_id": conversation_id,
                "conversation_turn_id": turn_id,
            })),
            summary_status: "pending".to_string(),
            summary_id: None,
            summarized_at: None,
            created_at: created_at.clone(),
        };
        if index == 0 {
            insert_transcript_fixture(&pool, &user_record).await;
        }
        let compact = EngineCompactTurn {
            id: format!("compact-{index}-{suffix}"),
            thread_id: thread_id.clone(),
            tenant_id: tenant.clone(),
            source_id: source.clone(),
            record_type: "message".to_string(),
            turn_id,
            user_record_id: user_record_id.clone(),
            user_created_at: created_at.clone(),
            user_record,
            final_assistant_record: None,
            has_process: false,
            tool_call_count: 0,
            thinking_count: 0,
            process_message_count: 0,
            updated_at: created_at.clone(),
        };
        sqlx::query(
            "INSERT INTO engine_compact_turns(\
             id,thread_id,tenant_id,source_id,record_type,turn_id,user_record_id,\
             user_created_at,updated_at,data) VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)",
        )
        .bind(&compact.id)
        .bind(&compact.thread_id)
        .bind(&compact.tenant_id)
        .bind(&compact.source_id)
        .bind(&compact.record_type)
        .bind(&compact.turn_id)
        .bind(&compact.user_record_id)
        .bind(timestamp(&compact.user_created_at).expect("user time"))
        .bind(timestamp(&compact.updated_at).expect("updated time"))
        .bind(json(&compact).expect("compact turn json"))
        .execute(&pool)
        .await
        .expect("insert compact turn");
    }

    let crate::models::CompactTurnsResponse {
        items,
        has_more,
        next_before,
        ..
    } = crate::repositories::records::list_compact_turn_slices(
        &pool,
        &thread_id,
        Some(&tenant),
        Some(&source),
        Some("conversation-a"),
        Some("message"),
        10,
        None,
        false,
    )
    .await
    .expect("list conversation compact turns");

    assert_eq!(items.len(), 2);
    assert!(items.iter().all(|item| item.transcript_extras.is_none()));
    assert_eq!(items[0].user_record.content, "request 0");
    assert!(!has_more);
    assert_eq!(next_before, None);

    // Reuse a pre-existing compact row with has_process=false and no
    // embedded follow-ups. Read it from another device using a history cursor.
    let crate::models::CompactTurnsResponse {
        items: mut page,
        has_more: more,
        next_before: next,
        ..
    } = crate::repositories::records::list_compact_turn_slices(
        &pool,
        &thread_id,
        Some(&tenant),
        Some(&source),
        Some("conversation-a"),
        Some("message"),
        1,
        Some(&items[1].turn_id),
        true,
    )
    .await
    .unwrap();
    assert!(!more);
    assert!(next.is_none());
    assert_eq!(page.len(), 1);
    let item = page.remove(0);
    assert_eq!(item.user_record.id, items[0].user_record.id);
    let extras = item.transcript_extras.expect("complete transcript");
    assert_eq!(
        extras
            .iter()
            .map(|r| r.content.as_str())
            .collect::<Vec<_>>(),
        ["guide-1", "guide-2", "callback"]
    );
    assert_eq!(
        extras[0].metadata.as_ref().unwrap()["ui_attachments"][0]["attachment_id"],
        "file-1"
    );

    // Corrupt one live follow-up. Its entire Turn must be quarantined and the
    // other Turn supplied from the scoped records, without exposing stale data.
    insert_transcript_fixture(&pool, &items[1].user_record).await;
    // The second Turn also contains a damaged hidden row. That row is outside
    // the visible transcript and must not invalidate the healthy Turn.
    sqlx::query(
        "UPDATE engine_records SET data=data-'content' WHERE tenant_id=$1 AND id IN ($2,$3)",
    )
    .bind(&tenant)
    .bind(format!("{}-1", items[0].user_record.id))
    .bind(format!("{}-3", items[1].user_record.id))
    .execute(&pool)
    .await
    .unwrap();
    let read = |limit| {
        crate::repositories::records::list_compact_turn_slices(
            &pool,
            &thread_id,
            Some(&tenant),
            Some(&source),
            Some("conversation-a"),
            Some("message"),
            limit,
            None,
            true,
        )
    };
    let partial = read(2).await.unwrap();
    assert_eq!(partial.unavailable_turn_ids, [items[0].turn_id.clone()]);
    assert_eq!(partial.items.len(), 1);
    assert_eq!(partial.items[0].turn_id, items[1].turn_id);
    // Even an entirely unreadable first page has a working older cursor.
    sqlx::query("UPDATE engine_compact_turns SET data=data-'user_created_at' WHERE tenant_id=$1 AND turn_id=$2")
        .bind(&tenant).bind(&items[1].turn_id).execute(&pool).await.unwrap();
    let boundary = read(1).await.unwrap();
    assert!(boundary.items.is_empty() && boundary.has_more);
    assert_eq!(boundary.next_before.as_ref(), Some(&items[1].turn_id));
    assert_eq!(boundary.unavailable_turn_ids, [items[1].turn_id.clone()]);

    sqlx::query("DELETE FROM engine_threads WHERE tenant_id=$1 AND source_id=$2 AND id=$3")
        .bind(&tenant)
        .bind(&source)
        .bind(&thread_id)
        .execute(&pool)
        .await
        .expect("delete fixture thread");
}

async fn insert_transcript_fixture(pool: &crate::db::Db, user: &EngineRecord) {
    for (index, name) in [
        "original", "guide-1", "guide-2", "hidden", "retired", "other", "tool", "calls", "summary",
        "callback",
    ]
    .into_iter()
    .enumerate()
    {
        let mut row = user.clone();
        if index != 0 {
            row.id = format!("{}-{index}", user.id);
            row.content = name.into();
            row.created_at = format!("2026-11-07T00:00:0{index}Z");
        }
        let metadata = row.metadata.as_mut().unwrap();
        match name {
            "guide-1" => metadata["ui_attachments"] = json!([{"attachment_id":"file-1"}]),
            "other" => metadata["conversation_id"] = json!("conversation-b"),
            "hidden" => metadata["hidden"] = json!(true),
            "tool" => row.role = "tool".into(),
            "calls" | "summary" | "callback" => {
                row.role = "assistant".into();
                if name == "calls" {
                    metadata["response_status"] = json!("tool_calls");
                }
                if name == "summary" {
                    metadata["type"] = json!("session_summary");
                }
            }
            _ => {}
        }
        sqlx::query("INSERT INTO engine_records \
            (tenant_id,source_id,thread_id,id,role,record_type,summary_status,created_at,data,recall_eligible) \
            VALUES($1,$2,$3,$4,$5,'message','pending',$6,$7,$8)")
            .bind(&row.tenant_id).bind(&row.source_id).bind(&row.thread_id)
            .bind(&row.id).bind(&row.role).bind(timestamp(&row.created_at).unwrap())
            .bind(json(&row).unwrap()).bind(name != "retired")
            .execute(pool).await.unwrap();
    }
}
