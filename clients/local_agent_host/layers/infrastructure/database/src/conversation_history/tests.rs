// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use sqlx::Row;
use std::time::Instant;

const ALTERNATIVE: &str = "CREATE INDEX candidate_attachments
    ON local_conversation_message_attachments(conversation_id,turn_id,message_id)";

fn turns() -> Vec<String> {
    (9991..=10000).map(|i| format!("t{i}")).collect()
}

async fn plan(connection: &mut SqliteConnection, sql: &str) -> Vec<String> {
    let sql = format!("EXPLAIN QUERY PLAN {sql}");
    let mut query = sqlx::query(sqlx::AssertSqlSafe(sql)).bind("c0");
    for id in turns() {
        query = query.bind(id);
    }
    query
        .fetch_all(connection)
        .await
        .unwrap()
        .into_iter()
        .map(|r| r.get(3))
        .collect()
}

#[tokio::test]
async fn page_attachments_use_turn_and_message_indexes_on_existing_databases() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("existing.sqlite3");
    let previous = SqliteClientStorage::connect_file(&path).await.unwrap();
    let version = previous.current_schema_version().await.unwrap();
    previous.pool.close().await;
    drop(previous);
    let db = SqliteClientStorage::connect_file(&path).await.unwrap();
    assert_eq!(db.current_schema_version().await.unwrap(), version);
    let mut conn = db.pool.acquire().await.unwrap();
    let ids = turns();
    let query = attachment_query("c0", &ids);
    let steps = plan(&mut conn, query.sql().as_str()).await;
    assert!(
        steps
            .iter()
            .any(|s| s.contains("SEARCH m") && s.contains("turn_id=?")),
        "{steps:?}"
    );
    assert!(
        steps
            .iter()
            .any(|s| s.contains("SEARCH a") && s.contains("message_id=?")),
        "{steps:?}"
    );
}

async fn measure(
    conn: &mut SqliteConnection,
    sql: &str,
    label: &str,
) -> Vec<LocalConversationAttachmentRecord> {
    let mut micros = vec![];
    let mut result = Vec::new();
    let ids = turns();
    for i in 0..42 {
        let mut query = sqlx::query(sqlx::AssertSqlSafe(sql.to_owned())).bind("c0");
        for id in &ids {
            query = query.bind(id);
        }
        let start = Instant::now();
        result = query
            .fetch_all(&mut *conn)
            .await
            .unwrap()
            .into_iter()
            .map(decode_attachment)
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        if i > 1 {
            micros.push(start.elapsed().as_micros());
        }
        assert_eq!(result.len(), 10);
    }
    micros.sort_unstable();
    println!(
        "{label} p50_us={} p95_us={} plan={:?}",
        micros[19],
        micros[37],
        plan(conn, sql).await
    );
    result
}

#[tokio::test]
#[ignore = "manual v60 attachment read, write and index size measurement"]
async fn measure_attachment_history() {
    let temp = tempfile::tempdir().unwrap();
    let db = SqliteClientStorage::connect_file(&temp.path().join("history.sqlite3"))
        .await
        .unwrap();
    let mut conn = db.pool.acquire().await.unwrap();
    let version: String = sqlx::query_scalar("SELECT sqlite_version()")
        .fetch_one(&mut *conn)
        .await
        .unwrap();
    println!("sqlite={version}");
    sqlx::raw_sql(
        "BEGIN;
         WITH RECURSIVE seq(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM seq WHERE i<9)
         INSERT INTO local_conversations(conversation_id,owner_user_id,title,version,created_at_unix_ms,updated_at_unix_ms)
         SELECT 'c'||i,'user','bench',1,i,i FROM seq;
         WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<100000)
         INSERT INTO local_agent_runs(run_id,owner_user_id,owner_entity_type,owner_entity_id,
           profile_key,model_config_ref,model_config_revision,capability_policy_revision,input_json,
           status,iteration,max_iterations,version,created_at_unix_ms,updated_at_unix_ms)
         SELECT 'r'||i,'user','conversation_turn','t'||i,'main_chat','m','r','c','{}','succeeded',0,8,1,i,i FROM seq;
         INSERT INTO local_conversation_turns(turn_id,conversation_id,user_message_id,run_id,status,
           created_at_unix_ms,updated_at_unix_ms)
         SELECT owner_entity_id,'c'||((created_at_unix_ms-1)/10000),'m'||created_at_unix_ms,
           run_id,'succeeded',created_at_unix_ms,updated_at_unix_ms FROM local_agent_runs;
         INSERT INTO local_conversation_messages(message_id,conversation_id,turn_id,ordinal,role,
           content_json,metadata_json,created_at_unix_ms)
         SELECT user_message_id,conversation_id,turn_id,created_at_unix_ms,'user','{}','{}',created_at_unix_ms
           FROM local_conversation_turns;
         INSERT INTO local_conversation_message_attachments
         SELECT 'a'||ordinal,conversation_id,turn_id,message_id,1,'file','text/plain',8,
           printf('%064d',0),'ref'||ordinal,'{}',ordinal FROM local_conversation_messages;
         COMMIT;").execute(&mut *conn).await.unwrap();
    let ids = turns();
    let current = attachment_query("c0", &ids);
    let old = "SELECT a.attachment_id, a.conversation_id, a.turn_id, a.message_id, a.ordinal,
         a.display_name, a.media_type, a.byte_size, a.sha256, a.authorized_local_ref,
         a.metadata_json, a.created_at_unix_ms FROM local_conversation_message_attachments a
         JOIN local_conversation_messages m ON m.message_id = a.message_id
         WHERE a.conversation_id = ? AND a.turn_id IN (?,?,?,?,?,?,?,?,?,?) ORDER BY m.ordinal, a.ordinal";
    let expected = measure(&mut conn, old, "original").await;
    assert_eq!(
        expected,
        measure(&mut conn, current.sql().as_str(), "existing-indexes").await
    );
    for candidate in [false, true] {
        if candidate {
            let start = Instant::now();
            sqlx::query(ALTERNATIVE).execute(&mut *conn).await.unwrap();
            println!("candidate_build_ms={}", start.elapsed().as_millis());
            assert_eq!(expected, measure(&mut conn, old, "candidate").await);
        }
        let bytes: i64 = sqlx::query_scalar(
            "SELECT (page_count-freelist_count)*page_size
            FROM pragma_page_count,pragma_freelist_count,pragma_page_size",
        )
        .fetch_one(&mut *conn)
        .await
        .unwrap();
        let mut writes = Vec::new();
        for i in 0..12 {
            sqlx::query("BEGIN").execute(&mut *conn).await.unwrap();
            let start = Instant::now();
            sqlx::query("INSERT INTO local_conversation_message_attachments
              SELECT 'new'||ordinal,conversation_id,turn_id,message_id,2,'file','text/plain',8,
                printf('%064d',0),'ref'||ordinal,'{}',ordinal FROM local_conversation_messages WHERE ordinal<=5000")
              .execute(&mut *conn).await.unwrap();
            if i > 1 {
                writes.push(start.elapsed().as_micros());
            }
            sqlx::query("ROLLBACK").execute(&mut *conn).await.unwrap();
        }
        writes.sort_unstable();
        println!(
            "candidate={candidate} db_bytes={bytes} insert_5000_p50_us={}",
            writes[4]
        );
    }
}
