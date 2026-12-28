import { z } from "zod";
import { requirementPage, matchesScope, type RequirementItem, type RequirementCursor, type RequirementScope } from "../domain/requirementInbox";
import { listen } from "@tauri-apps/api/event";
import { invoke } from "@tauri-apps/api/core";
import {
  requirementSurveyListSchema,
  requirementSurveySchema,
  requirementSurveyFollowUpSnapshotSchema,
  requirementSurveyPlanSchema,
  type RequirementSurveyAnswers,
} from "../domain/requirementSurvey";
import type { RequirementSurveyPort } from "../ports/RequirementSurveyPort";

export class TauriRequirementSurveyAdapter implements RequirementSurveyPort {
  async onPet(owner: string, open: (id: string) => void) {
    return listen<unknown>("pet-open-requirement", ({ payload }) => {
      const parsed = z.tuple([z.literal(owner), z.string().min(1)]).safeParse(payload);
      if (parsed.success) open(parsed.data[1]);
    });
  }

  async changes(ownerUserId: string, cursor: number | null) {
    return z.tuple([z.number().int(), z.boolean(), z.boolean()]).parse(
      await invoke("poll_requirement_changes", { ownerUserId, cursor }),
    );
  }

  async inbox(owner: string, scope: RequirementScope, cursor: RequirementCursor | null = null, limit = 30) {
    const page = requirementPage.parse(await invoke("list_requirement_items", {
      query: { ...scope, owner_user_id: owner, cursor, limit },
    }));
    if (page.items.length > limit || !page.items.every(item => matchesScope(item, scope))) throw Error("需求来源不匹配。");
    return page;
  }

  async read(ownerUserId: string, projectId: string, surveyId: string) {
    const survey = requirementSurveySchema.parse(await invoke("read_requirement_survey", { ownerUserId, projectId, surveyId }));
    if (survey.surveyId !== surveyId || survey.projectId !== projectId) throw Error("问卷来源不一致。");
    return survey;
  }

  async version(ownerUserId: string, item: RequirementItem, expectedRevision: number) {
    const plan = requirementSurveyPlanSchema.parse(await invoke("read_requirement_revision", {
      input: { ownerUserId, projectId: item.project_resource_id, surveyId: item.survey_id, expectedRevision },
    }));
    if (plan.planId !== item.plan_id || plan.revision !== expectedRevision || plan.projectId !== item.project_resource_id
      || !item.evidence_ids.includes(plan.sourceSurveyId)) throw Error("方案来源不一致。");
    return plan;
  }

  async revise(owner: string, item: RequirementItem, conversation: string, instruction: string) {
    if (!item.can_revise || !instruction.trim()) throw Error("请核对修改请求。");
    await invoke("revise_requirement_plan", { input: {
      owner_user_id: owner, project_resource_id: item.project_resource_id, source_conversation_id: conversation,
      transition: "planning", plan_id: item.plan_id, expected_revision: item.revision,
      expected_binding_version: item.binding_version, expected_markdown_sha256: item.markdown_sha256,
      revision_instruction: instruction.trim(),
    } });
  }

  async listProjectRequirementSurveys(ownerUserId: string, projectId: string) {
    return requirementSurveyListSchema.parse(
      await invoke("list_project_requirement_surveys", { ownerUserId, projectId }),
    );
  }

  async resolveProjectRequirementSurvey(
    ownerUserId: string,
    projectId: string,
    surveyId: string,
    expectedVersion: number,
    answers: RequirementSurveyAnswers,
  ) {
    return requirementSurveySchema.parse(
      await invoke("resolve_project_requirement_survey", {
        input: { ownerUserId, projectId, surveyId, expectedVersion, answers },
      }),
    );
  }

  async loadFollowUp(ownerUserId: string, projectId: string, surveyId: string) {
    return requirementSurveyFollowUpSnapshotSchema.parse(
      await invoke("load_requirement_survey_follow_up", { ownerUserId, projectId, surveyId }),
    );
  }

  async confirmPlan(
    ownerUserId: string,
    projectId: string,
    surveyId: string,
    expectedRevision: number,
    item?: RequirementItem,
  ) {
    return requirementSurveyPlanSchema.parse(
      await invoke("confirm_requirement_survey_plan", {
        input: { ownerUserId, projectId, surveyId, expectedRevision, ...(item && {
          expectedBindingVersion: item.binding_version, expectedMarkdownSha256: item.markdown_sha256,
        }) },
      }),
    );
  }

  async adoptPlan(ownerUserId: string, projectId: string, surveyId: string) {
    return requirementSurveyPlanSchema.parse(
      await invoke("adopt_requirement_survey_plan", {
        input: { ownerUserId, projectId, surveyId, expectedRevision: 0 },
      }),
    );
  }
}
