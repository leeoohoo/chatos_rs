// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_protocol::ListRequirementItemsCommand;
pub(super) fn query() -> ListRequirementItemsCommand {
    ListRequirementItemsCommand {
        owner_user_id: "user-1".into(),
        limit: 20,
        ..Default::default()
    }
}

#[tokio::test]
async fn inbox_preserves_hidden_pending_items_and_paginates_after_grouping() {
    let (storage, plan) = fixture().await;
    sqlx::query("INSERT INTO local_requirement_surveys
        (owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,title,
        questions_json,answers_json,status,version,created_at_unix_ms,updated_at_unix_ms,resolved_at_unix_ms)
        SELECT 'user-1','sample-' || i,'project-1','project-chat','run-proposal','Survey ' || i,
        '[]','{}','resolved',2,4000,5000+i,5000+i FROM generate_series(1,205) AS i")
        .execute(&storage.pool).await.unwrap();
    sqlx::query(
        "UPDATE local_requirement_surveys SET removed_at_unix_ms=5000 WHERE survey_id='survey-1'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    let mut q = query();
    let page = storage.list_requirement_items(&q).await.unwrap();
    assert_eq!(page.pending_count, 1);
    assert_eq!(page.items.len(), 20);
    assert_eq!(page.items[0].phase, "review");
    assert_eq!(page.items[0].plan_id.as_ref(), Some(&plan.plan_id));
    assert_eq!(page.items[1].survey_id, "sample-205");
    q.cursor = page.next_cursor;
    let next = storage.list_requirement_items(&q).await.unwrap();
    assert_eq!(next.pending_count, 1);
    assert_eq!(next.items[0].survey_id, "sample-186");
    q = query();
    q.survey_id = Some("survey-1".into());
    assert_eq!(
        storage.list_requirement_items(&q).await.unwrap().items[0].evidence_ids,
        vec!["survey-1"]
    );
    q.owner_user_id = "other".into();
    assert!(storage
        .list_requirement_items(&q)
        .await
        .unwrap()
        .items
        .is_empty());
    storage
        .confirm_requirement_plan(&idempotency("inbox-confirm"), &confirmation(1), 7000)
        .await
        .unwrap();
    q.owner_user_id = "user-1".into();
    let after = storage.list_requirement_items(&q).await.unwrap();
    assert_eq!(after.pending_count, 0);
    assert!(after.items[0].resumed);
    assert_eq!(after.items[0].phase, "confirmed");
    let mut q = query();
    q.source_run_id = Some(plan.source_run_id);
    q.include_removed = true;
    let history = storage.list_requirement_items(&q).await.unwrap();
    assert!(history.items.iter().any(|i| i.survey_id == "survey-1"));
    q.source_run_id = Some("other-run".into());
    assert!(storage
        .list_requirement_items(&q)
        .await
        .unwrap()
        .items
        .is_empty());
}

#[tokio::test]
async fn main_review_can_be_revised_once_without_confirming_or_releasing_ordinary_waits() {
    let (storage, plan) = waiting_review().await;
    let page = storage.list_requirement_items(&query()).await.unwrap();
    let item = &page.items[0];
    assert_eq!(item.phase, "review");
    assert!(item.can_revise);
    let request = TransitionRequirementWorkflowCommand {
        owner_user_id: plan.owner_user_id.clone(),
        project_resource_id: plan.project_resource_id.clone(),
        source_conversation_id: plan.source_conversation_id.clone(),
        plan_id: plan.plan_id.clone(),
        expected_revision: plan.revision,
        expected_markdown_sha256: item.markdown_sha256.clone().unwrap(),
        expected_binding_version: item.binding_version.unwrap(),
        transition: RequirementWorkflowTransition::Planning,
        revision_instruction: Some("Keep this proposal read only".into()),
    };
    let mut stale = request.clone();
    stale.expected_binding_version += 1;
    assert!(storage
        .transition_requirement_workflow(&idempotency("stale-revise"), &stale, 3490)
        .await
        .is_err());
    let command = idempotency("revise-main");
    let receipt = storage
        .transition_requirement_workflow(&command, &request, 3500)
        .await
        .unwrap();
    assert_eq!(receipt["transitioned"], true);
    assert_eq!(
        storage
            .transition_requirement_workflow(&command, &request, 3501)
            .await
            .unwrap(),
        receipt
    );
    assert!(storage
        .transition_requirement_workflow(&idempotency("repeat"), &request, 3502)
        .await
        .is_err());
    let after = storage.list_requirement_items(&query()).await.unwrap();
    assert_eq!(after.pending_count, 0);
    assert_eq!(after.items[0].phase, "revising");
    let resumed = storage.get_run(&plan.source_run_id).await.unwrap().unwrap();
    assert_eq!(resumed.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(
        resumed.input["requirement_plan_binding"]["markdown"],
        plan.markdown
    );
    assert_eq!(
        resumed.input["requirement_plan_binding"]["revision_instruction"],
        "Keep this proposal read only"
    );
    assert_eq!(
        storage
            .get_requirement_plan("user-1", &plan.source_survey_id, None)
            .await
            .unwrap(),
        Some(plan)
    );
}

#[tokio::test]
async fn waiting_for_unrelated_input_does_not_enable_confirmation() {
    let (storage, plan) = waiting_review().await;
    sqlx::query("UPDATE local_agent_events SET event_type='unrelated_input' WHERE event_type='requirement_plan_waiting'").execute(&storage.pool).await.unwrap();
    let page = storage.list_requirement_items(&query()).await.unwrap();
    assert_eq!(page.pending_count, 0);
    assert!(!page.items[0].can_revise);
    let mut confirm = confirmation(1);
    confirm.survey_id = plan.source_survey_id;
    assert!(storage
        .confirm_requirement_plan(&idempotency("wrong-wait"), &confirm, 4000)
        .await
        .is_err());
}

#[tokio::test]
async fn citation_must_match_a_confirmed_revision_in_the_exact_conversation() {
    let (storage, plan) = fixture().await;
    let message = format!("[Plan v2 · {}] [Plan v1 · {}]", plan.plan_id, plan.plan_id);
    let mut connection = storage.pool.acquire().await.unwrap();
    use crate::requirement_plan_store::recent_confirmed_plan_refs;
    assert!(recent_confirmed_plan_refs(
        &mut connection,
        "user-1",
        "project-1",
        "project-chat",
        &message
    )
    .await
    .unwrap()
    .is_empty());
    drop(connection);
    storage
        .confirm_requirement_plan(&idempotency("confirm-citation"), &confirmation(1), 5000)
        .await
        .unwrap();
    let mut connection = storage.pool.acquire().await.unwrap();
    let refs = recent_confirmed_plan_refs(
        &mut connection,
        "user-1",
        "project-1",
        "project-chat",
        &message,
    )
    .await
    .unwrap();
    assert_eq!(refs.len(), 1);
    assert_eq!(refs[0]["revision"], 1);
    assert_eq!(refs[0]["cited_in_message"], true);
    for (owner, scope, chat) in [
        ("other", "project-1", "project-chat"),
        ("user-1", "other", "project-chat"),
        ("user-1", "project-1", "other"),
    ] {
        assert!(
            recent_confirmed_plan_refs(&mut connection, owner, scope, chat, &message)
                .await
                .unwrap()
                .is_empty()
        );
    }
}

#[tokio::test]
async fn stale_displayed_binding_is_rejected_and_exact_confirmation_dispatches_once() {
    let (storage, plan) = waiting_review().await;
    let item = storage
        .list_requirement_items(&query())
        .await
        .unwrap()
        .items
        .remove(0);
    let mut req = confirmation(1);
    req.survey_id = plan.source_survey_id;
    req.expected_binding_version = item.binding_version;
    req.expected_markdown_sha256 = Some("a".repeat(64));
    assert!(storage
        .confirm_requirement_plan(&idempotency("wrong-hash"), &req, 3500)
        .await
        .is_err());
    req.expected_markdown_sha256 = item.markdown_sha256;
    req.expected_binding_version = Some(item.binding_version.unwrap() + 1);
    assert!(storage
        .confirm_requirement_plan(&idempotency("wrong-version"), &req, 3501)
        .await
        .is_err());
    req.expected_binding_version = item.binding_version;
    let confirmed = storage
        .confirm_requirement_plan(&idempotency("exact-version"), &req, 3502)
        .await
        .unwrap();
    assert_eq!(confirmed.confirmed_at_unix_ms, Some(3502));
    let retry = storage
        .confirm_requirement_plan(&idempotency("another-click"), &req, 3503)
        .await
        .unwrap();
    assert_eq!(confirmed, retry);
    let events:i64=sqlx::query_scalar("SELECT count(*) FROM local_agent_events WHERE event_type='requirement_plan_dispatch_scheduled'").fetch_one(&storage.pool).await.unwrap();
    assert_eq!(events, 1);
}
