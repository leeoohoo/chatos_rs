// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

// Only materialize the sort key. Status counts and task details come from
// the selected graphs in the same read transaction. One graph may contain
// tasks belonging to different projects.

#[cfg(test)]
mod tests {
    use crate::{task_query_store::list_graphs, PostgresClientStorage};
    use chatos_local_agent_protocol::{LocalTaskGraphListScope, LocalTaskGraphPage};

    async fn seed(db: &PostgresClientStorage) {
        sqlx::raw_sql(
            r#"
            INSERT INTO local_task_graphs VALUES
              ('a','user','conversation_turn','t1',1),
              ('b','user','conversation_turn','t2',1),
              ('c','other','conversation_turn','t3',1);
            WITH data(id,graph,input,ts,state) AS (VALUES
              ('1','a','{"project_id":"p"}',8,'succeeded'),
              ('2','a','{"project_id":"p"}',5,'ready'),
              ('3','a','{"project_id":"q"}',100,'ready'),
              ('4','b','{"project_id":"p"}',8,'ready'),
              ('5','c','{"project_id":"p"}',90,'ready'),
              ('6','a','{',120,'ready'),
              ('7','b','{}',130,'ready'))
            INSERT INTO local_tasks(task_id,graph_id,title,profile_key,model_config_ref,
                model_config_revision,capability_policy_revision,input_json,max_iterations,
                status,version,created_at_unix_ms,updated_at_unix_ms)
            SELECT id,graph,'task','task_execution','m','v','policy',input,5,state,1,1,ts FROM data;
        "#,
        )
        .execute(&db.pool)
        .await
        .unwrap();
    }

    async fn page(
        db: &PostgresClientStorage,
        project: &str,
        cursor: Option<(i64, &str)>,
    ) -> LocalTaskGraphPage {
        let (ts, id) = cursor.unzip();
        list_graphs(
            db,
            "user",
            LocalTaskGraphListScope::All,
            Some(project),
            None,
            None,
            ts,
            id,
            1,
        )
        .await
        .unwrap()
    }

    #[tokio::test]
    async fn live_inserts_page_by_project_owner_and_tied_timestamp() {
        let db = PostgresClientStorage::connect_isolated().await.unwrap();
        seed(&db).await;
        {
            let first = page(&db, "p", None).await;
            assert_eq!(first.graphs[0].graph_id, "b");
            assert_eq!(first.next_before_updated_at_unix_ms, Some(8));
            assert_eq!(first.next_before_graph_id.as_deref(), Some("b"));
            let next = page(&db, "p", Some((8, "b"))).await;
            let graph = &next.graphs[0];
            assert_eq!(graph.graph_id, "a");
            assert_eq!(
                (
                    graph.task_count,
                    graph.succeeded_task_count,
                    graph.updated_at_unix_ms
                ),
                (2, 1, 8)
            );
            assert_eq!(next.delivery_tasks.unwrap().len(), 2);
            assert!(next.next_before_graph_id.is_none());
            assert_eq!(page(&db, "q", None).await.graphs[0].updated_at_unix_ms, 100);
        }
    }

    #[tokio::test]
    async fn project_activity_tracks_rollbacks_moves_and_removals() {
        let db = PostgresClientStorage::connect_isolated().await.unwrap();
        seed(&db).await;
        let mut tx = db.pool.begin().await.unwrap();
        sqlx::query("UPDATE local_tasks SET updated_at_unix_ms=12 WHERE task_id='1'")
            .execute(&mut *tx)
            .await
            .unwrap();
        tx.rollback().await.unwrap();
        assert_eq!(page(&db, "p", None).await.graphs[0].graph_id, "b");
        sqlx::query("UPDATE local_tasks SET updated_at_unix_ms=12 WHERE task_id='1'")
            .execute(&db.pool)
            .await
            .unwrap();
        assert_eq!(page(&db, "p", None).await.graphs[0].graph_id, "a");
        sqlx::query("UPDATE local_tasks SET updated_at_unix_ms=2 WHERE task_id='1'")
            .execute(&db.pool)
            .await
            .unwrap();
        assert_eq!(page(&db, "p", None).await.graphs[0].graph_id, "b");
        assert_eq!(
            page(&db, "p", Some((8, "b"))).await.graphs[0].updated_at_unix_ms,
            5
        );
        sqlx::query(
            "UPDATE local_tasks SET input_json=json_build_object('project_id','p') WHERE task_id='3'",
        )
        .execute(&db.pool)
        .await
        .unwrap();
        assert!(page(&db, "q", None).await.graphs.is_empty());
        assert_eq!(page(&db, "p", None).await.graphs[0].updated_at_unix_ms, 100);
        sqlx::query("DELETE FROM local_tasks WHERE task_id='3'")
            .execute(&db.pool)
            .await
            .unwrap();
        assert_eq!(page(&db, "p", None).await.graphs[0].graph_id, "b");
        sqlx::query("UPDATE local_task_graphs SET owner_user_id='other' WHERE graph_id='b'")
            .execute(&db.pool)
            .await
            .unwrap();
        assert_eq!(page(&db, "p", None).await.graphs[0].graph_id, "a");
        sqlx::query("DELETE FROM local_task_graphs WHERE graph_id='a'")
            .execute(&db.pool)
            .await
            .unwrap();
        assert!(page(&db, "p", None).await.graphs.is_empty());
    }
}
