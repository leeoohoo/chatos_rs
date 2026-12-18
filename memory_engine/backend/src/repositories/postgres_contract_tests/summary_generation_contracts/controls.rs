// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn explicit_memory_controls_survive_retry_and_withdraw_derived_recall() {
    use crate::repositories::{memory_facts, memory_user_controls as controls};
    use memory_engine_sdk::MemoryReviewAction;

    let Some(pool) = pool().await else { return };
    let MixedSummary {
        tenant,
        source,
        thread_id,
        subject,
        record_id,
        independent_record,
        summary,
        payload,
    } = mixed_summary(&pool).await;
    let fact_id = payload["open_items"][0]["fact_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let independent_fact = payload["open_items"][1]["fact_id"].as_str().unwrap();

    let edit = |partition, revision, operation_id, action| controls::Change {
        boundary: controls::ReviewBoundary {
            tenant: &tenant,
            source: &source,
            kind: "thread",
            key: &thread_id,
            partition,
        },
        fact_id: &fact_id,
        actor: &tenant,
        expected_revision: revision,
        operation_id,
        action,
    };
    assert!(matches!(
        controls::change(
            &pool,
            edit(
                Some("project:other"),
                0,
                Uuid::new_v4(),
                MemoryReviewAction::Pin
            )
        )
        .await,
        Err(controls::ControlError::Missing)
    ));
    let before = controls::epoch(&pool, &tenant, &source).await.unwrap();
    let operation = Uuid::new_v4();
    let correct = || {
        edit(
            Some(PARTITION),
            0,
            operation,
            MemoryReviewAction::Correct {
                replacement: "Release certified".into(),
            },
        )
    };
    let (first, retry) = tokio::join!(
        controls::change(&pool, correct()),
        controls::change(&pool, correct()),
    );
    let first = first.unwrap();
    assert_eq!(retry.unwrap().revision, first.revision);
    assert_eq!(
        first.revision,
        controls::epoch(&pool, &tenant, &source).await.unwrap()
    );
    assert!(first.revision > before);
    assert!(matches!(
        controls::change(
            &pool,
            edit(Some(PARTITION), 0, Uuid::new_v4(), MemoryReviewAction::Pin)
        )
        .await,
        Err(controls::ControlError::Changed)
    ));
    let fixed = controls::change(
        &pool,
        edit(
            Some(PARTITION),
            first.revision,
            Uuid::new_v4(),
            MemoryReviewAction::Pin,
        ),
    )
    .await
    .unwrap();
    let preferred =
        memory_facts::list_user_preferred(&pool, &tenant, &source, &thread_id, PARTITION, &subject)
            .await
            .unwrap();
    assert_eq!(preferred.len(), 1);
    assert!(preferred[0].pinned && preferred[0].corrected);
    assert_eq!(
        &preferred[0].fact_value.as_ref().unwrap().0,
        &json!("Release certified")
    );
    let matching = memory_facts::search_relevant(
        &pool,
        &tenant,
        &source,
        &thread_id,
        PARTITION,
        &[],
        "certified",
        10,
    )
    .await
    .unwrap();
    assert!(matching
        .iter()
        .any(|hit| hit.fact_id == fact_id && hit.corrected));

    let corrected_at: chrono::DateTime<chrono::Utc> =
        sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&pool)
            .await
            .unwrap();
    let change = async |revision, action| {
        controls::change(
            &pool,
            edit(Some(PARTITION), revision, Uuid::new_v4(), action),
        )
        .await
        .unwrap()
    };
    let cleared = change(fixed.revision, MemoryReviewAction::ClearCorrection).await;
    let scope_id = controls::scope_id(
        &pool,
        &edit(
            Some(PARTITION),
            cleared.revision,
            Uuid::new_v4(),
            MemoryReviewAction::Unpin,
        )
        .boundary,
    )
    .await
    .unwrap()
    .unwrap();
    let review_at = async |as_of| {
        crate::repositories::memory_dream_history::timeline(
            &pool,
            crate::repositories::memory_dream_history::TimelineScope {
                tenant: &tenant,
                source: &source,
                id: scope_id,
                fact_key: None,
                as_of,
                limit: 20,
            },
        )
        .await
        .unwrap()
        .into_iter()
        .find(|fact| fact.fact_id == fact_id)
        .unwrap()
    };
    assert_eq!(
        review_at(Some(corrected_at)).await.value.0,
        json!("Release certified")
    );
    let current = review_at(None).await;
    assert_eq!(current.value.0, json!("Awaiting certification"));
    assert!(current.pinned && !current.corrected);
    let lowered = change(cleared.revision, MemoryReviewAction::Deprioritize).await;
    assert!(review_at(None).await.deprioritized);
    let restored = change(lowered.revision, MemoryReviewAction::RestorePriority).await;
    assert!(!review_at(None).await.deprioritized);
    let corrected = change(
        restored.revision,
        MemoryReviewAction::Correct {
            replacement: "Release certified".into(),
        },
    )
    .await;

    let receipt = controls::change(
        &pool,
        edit(
            Some(PARTITION),
            corrected.revision,
            Uuid::new_v4(),
            MemoryReviewAction::Forget,
        ),
    )
    .await
    .unwrap();
    assert!(receipt.revision > corrected.revision);
    let forgotten = memory_facts::search_relevant(
        &pool,
        &tenant,
        &source,
        &thread_id,
        PARTITION,
        &[],
        "certified",
        10,
    )
    .await
    .unwrap();
    assert!(forgotten.is_empty());
    let retained = memory_facts::search_relevant(
        &pool,
        &tenant,
        &source,
        &thread_id,
        PARTITION,
        &[],
        "Frankfurt",
        10,
    )
    .await
    .unwrap();
    assert!(retained.iter().any(|hit| hit.fact_id == independent_fact));
    let recent = crate::repositories::records::list_context_records_for_project(
        &pool,
        &tenant,
        &source,
        &thread_id,
        Some(PARTITION),
        None,
        20,
    )
    .await
    .unwrap();
    assert_eq!(recent.len(), 1);
    assert_eq!(recent[0].id, independent_record);
    let mixed_summary_withheld: bool =
        sqlx::query_scalar("SELECT engine_memory_output_withheld($1,$2,'thread_summary',$3)")
            .bind(&tenant)
            .bind(&source)
            .bind(&summary.id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert!(mixed_summary_withheld);
    assert!(crate::repositories::records::get_record_by_id(
        &pool,
        &record_id,
        &tenant,
        &source,
        Some(&thread_id)
    )
    .await
    .unwrap()
    .is_some());
    let retained_corrections=sqlx::query_scalar::<_,i64>(
        "SELECT count(*) FROM engine_memory_user_actions WHERE tenant_id=$1 AND source_id=$2 AND correction_value IS NOT NULL",
    ).bind(&tenant).bind(&source).fetch_one(&pool).await.unwrap();
    assert_eq!(retained_corrections, 0);
    assert!(controls::verify_generation_inputs(&pool,&json!({
        "tenant_id":tenant,"source_id":source,"generation":{"input_manifest":{"inputs":[{"id":record_id}]}}
    })).await.is_err());
}
