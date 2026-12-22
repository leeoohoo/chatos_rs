// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use sqlx::Row;

fn turns() -> Vec<String> {
    (9991..=10000).map(|i| format!("t{i}")).collect()
}

async fn plan(connection: &mut PgConnection, sql: &str) -> Vec<String> {
    let sql = format!("EXPLAIN {sql}");
    let mut query = sqlx::query(sqlx::AssertSqlSafe(sql)).bind("c0");
    for id in turns() {
        query = query.bind(id);
    }
    query
        .fetch_all(connection)
        .await
        .unwrap()
        .into_iter()
        .map(|r| r.get(0))
        .collect()
}

#[tokio::test]
async fn page_attachments_use_turn_and_message_indexes_on_existing_databases() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("existing.pgstore");
    let previous = PostgresClientStorage::connect_local(&path).await.unwrap();
    let version = sqlx::query_scalar::<_, i64>("SELECT version FROM client_schema")
        .fetch_one(&previous.pool)
        .await
        .unwrap();
    previous.pool.close().await;
    drop(previous);
    let db = PostgresClientStorage::connect_local(&path).await.unwrap();
    assert_eq!(
        sqlx::query_scalar::<_, i64>("SELECT version FROM client_schema")
            .fetch_one(&db.pool)
            .await
            .unwrap(),
        version
    );
    let mut conn = db.pool.acquire().await.unwrap();
    sqlx::query("SET enable_seqscan = off")
        .execute(&mut *conn)
        .await
        .unwrap();
    let ids = turns();
    let query = attachment_query("c0", &ids);
    let steps = plan(&mut conn, query.sql().as_str()).await;
    assert!(
        steps
            .iter()
            .any(|s| s.contains("Index") && s.contains("local_conversation_messages_")),
        "{steps:?}"
    );
    assert!(
        steps
            .iter()
            .any(|s| s.contains("message_id") && s.contains("Index Cond")),
        "{steps:?}"
    );
}
