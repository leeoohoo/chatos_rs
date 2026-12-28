import type { RequirementCursor, RequirementItem, RequirementScope, requirementPage } from "../domain/requirementInbox";
import type { z } from "zod";
import type {
  RequirementSurvey,
  RequirementSurveyAnswers,
  RequirementSurveyFollowUpSnapshot,
  RequirementSurveyPlan,
} from "../domain/requirementSurvey";

export interface RequirementSurveyPort {
  listProjectRequirementSurveys(
    ownerUserId: string,
    projectId: string,
  ): Promise<RequirementSurvey[]>;
  resolveProjectRequirementSurvey(
    ownerUserId: string,
    projectId: string,
    surveyId: string,
    expectedVersion: number,
    answers: RequirementSurveyAnswers,
  ): Promise<RequirementSurvey>;
  loadFollowUp(
    ownerUserId: string,
    projectId: string,
    surveyId: string,
  ): Promise<RequirementSurveyFollowUpSnapshot>;
  confirmPlan(
    ownerUserId: string,
    projectId: string,
    surveyId: string,
    expectedRevision: number,
    item?: RequirementItem,
  ): Promise<RequirementSurveyPlan>;
  adoptPlan(
    ownerUserId: string,
    projectId: string,
    surveyId: string,
  ): Promise<RequirementSurveyPlan>;
}

export interface RequirementInboxPort extends RequirementSurveyPort {
  inbox(owner: string, scope: RequirementScope, cursor?: RequirementCursor | null, limit?: number): Promise<z.infer<typeof requirementPage>>;
  onPet(owner: string, open: (id: string) => void): Promise<() => void>;
  changes(owner: string, cursor: number | null): Promise<[number, boolean, boolean]>;
  read(owner: string, project: string, id: string): Promise<RequirementSurvey>;
  version(owner: string, item: RequirementItem, revision: number): Promise<RequirementSurveyPlan>;
  revise(owner: string, item: RequirementItem, conversation: string, instruction: string): Promise<void>;
}
