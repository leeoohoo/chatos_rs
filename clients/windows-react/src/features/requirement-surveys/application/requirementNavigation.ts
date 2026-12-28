import { create } from "zustand";
import type { RequirementScope } from "../domain/requirementInbox";
import type { RequirementSurvey, RequirementSurveyAnswers } from "../domain/requirementSurvey";

interface Navigation {
  owner: string;
  target: RequirementScope | null;
  count: number;
  visibleConversation: string | null;
  destination: { conversation: string; reference?: string } | null;
  drafts: Map<string, { version: number; answers: RequirementSurveyAnswers }>;
}

export const useRequirementNavigation = create<Navigation>(() => ({
  owner: "", target: null, count: 0, visibleConversation: null, destination: null, drafts: new Map(),
}));

export function resetRequirements(owner = "") {
  useRequirementNavigation.setState({ owner, target: null, count: 0, visibleConversation: null, destination: null, drafts: new Map() });
}

export function openRequirements(target: RequirementScope) {
  useRequirementNavigation.setState({ target });
}

export function requirementDraft(owner: string, survey: RequirementSurvey, answers?: RequirementSurveyAnswers) {
  const state = useRequirementNavigation.getState();
  if (state.owner !== owner) return;
  const drafts = state.drafts;
  if (survey.status !== "open" || drafts.get(survey.surveyId)?.version !== survey.version) {
    drafts.delete(survey.surveyId);
  }
  if (answers && survey.status === "open") drafts.set(survey.surveyId, { version: survey.version, answers });
  return drafts.get(survey.surveyId)?.answers;
}
