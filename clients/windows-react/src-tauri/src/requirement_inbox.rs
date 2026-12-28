use super::*;
use chatos_local_agent_protocol::{
    ListRequirementItemsCommand, RequirementItem, RequirementItemPage,
    RequirementWorkflowTransition, TransitionRequirementWorkflowCommand,
};

#[tauri::command]
pub(crate) async fn list_requirement_items(
    query: ListRequirementItemsCommand,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, HostManager>,
) -> Result<RequirementItemPage, String> {
    query.validate()?;
    let owner = query.owner_user_id.clone();
    validate_owner(&owner)?;
    let generation = authentication.session_generation_for_owner(&owner).await?;
    let HostResult::RequirementItems { page } = manager
        .execute(HostCommand::ListRequirementItems(query))
        .await?
    else {
        return Err("无法读取需求与方案。".into());
    };
    authentication
        .require_session_generation(&owner, generation)
        .await?;
    Ok(page)
}

pub(super) async fn summary(
    manager: &HostManager,
    survey: &LocalRequirementSurvey,
) -> Result<RequirementItem, String> {
    let query = ListRequirementItemsCommand {
        owner_user_id: survey.owner_user_id.clone(),
        project_resource_id: Some(survey.project_resource_id.clone()),
        survey_id: Some(survey.survey_id.clone()),
        limit: 1,
        ..Default::default()
    };
    let HostResult::RequirementItems { page } = manager
        .execute(HostCommand::ListRequirementItems(query))
        .await?
    else {
        return Err("无法读取方案关联。".into());
    };
    page.items
        .into_iter()
        .next()
        .filter(|item| {
            item.survey_id == survey.survey_id
                && item.project_resource_id == survey.project_resource_id
                && item.source_conversation_id == survey.source_conversation_id
        })
        .ok_or_else(|| "需求来源不一致。".into())
}

pub(super) fn verify(
    survey: &LocalRequirementSurvey,
    plan: &LocalRequirementPlan,
    item: &RequirementItem,
) -> Result<(), String> {
    use sha2::{Digest, Sha256};
    if item.revision == Some(plan.revision)
        && (item.phase == "review" || item.markdown_sha256.is_some())
    {
        let digest = format!("{:x}", Sha256::digest(plan.markdown.as_bytes()));
        if item.markdown_sha256.as_ref() != Some(&digest) {
            return Err("方案正文已变化，请重新审阅。".into());
        }
    }
    if plan.owner_user_id != survey.owner_user_id
        || plan.project_resource_id != survey.project_resource_id
        || plan.revision == 0
        || plan.markdown.trim().is_empty()
        || item.survey_id != survey.survey_id
        || item.project_resource_id != survey.project_resource_id
        || item.source_conversation_id != survey.source_conversation_id
        || item.plan_id.as_ref() != Some(&plan.plan_id)
        || !item.evidence_ids.contains(&plan.source_survey_id)
        || !item.evidence_ids.contains(&survey.survey_id)
    {
        return Err("需求方案来源或关联不一致。".into());
    }
    Ok(())
}

#[tauri::command]
pub(crate) async fn read_requirement_survey(
    owner_user_id: String,
    project_id: String,
    survey_id: String,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, HostManager>,
) -> Result<ProjectRequirementSurvey, String> {
    validate_owner(&owner_user_id)?;
    validate_identifier(&project_id)?;
    validate_identifier(&survey_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let survey = get_survey(&manager, &owner_user_id, &project_id, &survey_id).await?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    Ok(project_survey(survey))
}

#[tauri::command]
pub(crate) async fn read_requirement_revision(
    input: RequirementSurveyPlanInput,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, HostManager>,
) -> Result<RequirementSurveyPlan, String> {
    validate_plan_input(&input)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let survey = get_survey(
        &manager,
        &input.owner_user_id,
        &input.project_id,
        &input.survey_id,
    )
    .await?;
    let plan = get_plan(
        &manager,
        &input.owner_user_id,
        &input.survey_id,
        Some(input.expected_revision),
    )
    .await?
    .filter(|plan| plan.revision == input.expected_revision)
    .ok_or("无法读取历史版本。")?;
    verify(&survey, &plan, &summary(&manager, &survey).await?)?;
    authentication
        .require_session_generation(&input.owner_user_id, generation)
        .await?;
    Ok(project_plan(plan))
}

#[tauri::command]
pub(crate) async fn revise_requirement_plan(
    input: TransitionRequirementWorkflowCommand,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, HostManager>,
) -> Result<(), String> {
    validate_owner(&input.owner_user_id)?;
    input.validate()?;
    if input.transition != RequirementWorkflowTransition::Planning {
        return Err("仅允许请求修改。".into());
    }
    let owner = input.owner_user_id.clone();
    let generation = authentication.session_generation_for_owner(&owner).await?;
    let id = input.plan_id.clone();
    let revision = input.expected_revision;
    let HostResult::RequirementRevisionRequested { receipt } = manager
        .execute(HostCommand::ReviseRequirementPlan(input))
        .await?
    else {
        return Err("未收到修订回执。".into());
    };
    authentication
        .require_session_generation(&owner, generation)
        .await?;
    if receipt["plan_id"] != id
        || receipt["revision"] != revision
        || receipt["state"] != "planning"
        || receipt["transitioned"] != true
    {
        return Err("请刷新核对修订状态。".into());
    }
    Ok(())
}

#[tauri::command]
pub(crate) async fn poll_requirement_changes(
    owner_user_id: String,
    cursor: Option<i64>,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, HostManager>,
) -> Result<(i64, bool, bool), String> {
    use chatos_local_agent_protocol::{
        GetEventCursorCommand, ListEventsCommand, LocalAgentEventPayloadMode,
    };
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let page = if let Some(after_cursor) = cursor {
        let HostResult::Events {
            events,
            next_cursor,
        } = manager
            .execute(HostCommand::ListEvents(ListEventsCommand {
                owner_user_id: owner_user_id.clone(),
                after_cursor,
                limit: 100,
                run_id: None,
                event_type: None,
                newest_first: false,
                payload_mode: LocalAgentEventPayloadMode::Routing,
            }))
            .await?
        else {
            return Err("事件不可用。".into());
        };
        let affected = events.iter().any(|e| {
            e.event_type.starts_with("requirement_")
                || matches!(
                    e.event_type.as_str(),
                    "user_input_requested"
                        | "run_cancelled"
                        | "run_succeeded"
                        | "run_failed"
                        | "run_needs_review"
                        | "run_paused"
                        | "continuation_requested"
                )
        });
        (
            next_cursor,
            affected,
            events.len() == 100 && next_cursor > after_cursor,
        )
    } else {
        let HostResult::EventCursor { cursor } = manager
            .execute(HostCommand::GetEventCursor(GetEventCursorCommand {
                owner_user_id: owner_user_id.clone(),
            }))
            .await?
        else {
            return Err("事件游标不可用。".into());
        };
        (cursor, true, false)
    };
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    Ok(page)
}
