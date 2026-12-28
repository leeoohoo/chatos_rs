import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import cases from "../../../../../contracts/local-agent/v54/fixtures/requirement-records.json";
import { useRequirementSurveyFollowUpStore } from "../application/requirementSurveyFollowUpStore";
import { openRequirements, requirementDraft, resetRequirements, useRequirementNavigation } from "../application/requirementNavigation";
import { changedLines, requirementItem, reviewable, type RequirementScope } from "../domain/requirementInbox";
import { requirementSurveyListSchema, requirementSurveyPlanSchema, requirementSurveyFollowUpSnapshotSchema, requirementSurveySchema } from "../domain/requirementSurvey";
import type { RequirementInboxPort } from "../ports/RequirementSurveyPort";
import { RequirementInbox } from "./RequirementInbox";
import { requirementAction } from "../../conversation-history/domain/conversationHistory";

const samples = cases.map(({ survey: s, plan: p, item }) => ({
  item: requirementItem.parse(item),
  survey: requirementSurveySchema.parse({
    surveyId: s.survey_id, projectId: s.project_resource_id, sourceConversationId: s.source_conversation_id,
    sourceRunId: s.source_run_id, sourceTaskId: s.source_task_id, title: s.title, description: s.description,
    questions: s.questions.map(q => ({ prompt: q.prompt, responseKind: q.response_kind, questionId: q.question_id,
      options: q.options, required: q.required })),
    answers: s.answers, status: s.status, version: s.version, createdAtUnixMs: s.created_at_unix_ms,
    updatedAtUnixMs: s.updated_at_unix_ms, resolvedAtUnixMs: s.resolved_at_unix_ms,
  }),
  plan: p && requirementSurveyPlanSchema.parse({
    planId: p.plan_id, revision: p.revision, projectId: p.project_resource_id, sourceConversationId: p.source_conversation_id,
    sourceSurveyId: p.source_survey_id, sourceRunId: p.source_run_id, title: p.title, markdown: p.markdown,
    createdAtUnixMs: p.created_at_unix_ms, confirmedAtUnixMs: p.confirmed_at_unix_ms,
  }),
}));

function setup(index: number, overrides: Partial<RequirementInboxPort> = {}) {
  const { item, survey, plan } = samples[index];
  const port: RequirementInboxPort = {
    onPet: vi.fn(async () => () => undefined),
    changes: vi.fn(async (): Promise<[number, boolean, boolean]> => [1, true, false]),
    inbox: vi.fn(async (_owner: string, scope: RequirementScope) => ({
      items: !scope.survey_id || scope.survey_id === survey.surveyId ? [item] : [], pending_count: 1, next_cursor: null,
    })),
    read: vi.fn(async () => survey),
    version: vi.fn(async () => plan!),
    confirmPlan: vi.fn(async () => ({ ...plan!, confirmedAtUnixMs: 24 })),
    resolveProjectRequirementSurvey: vi.fn(async () => ({ ...survey, status: "resolved" as const, answers: { goal: "demo" } })),
    listProjectRequirementSurveys: vi.fn(), revise: vi.fn(), loadFollowUp: vi.fn(), adoptPlan: vi.fn(),
    ...overrides,
  };
  render(<RequirementInbox ready owner="user" port={port} workspace={{ projects: [], contacts: [] }}
    legacy={vi.fn()} openConversation={vi.fn()} openTeam={vi.fn()} />);
  act(() => openRequirements({ survey_id: item.survey_id }));
  return port;
}

afterEach(() => {
  cleanup();
  useRequirementSurveyFollowUpStore.getState().reset();
  resetRequirements();
});

describe("shared requirement inbox", () => {
  it("compares insertions, deletions and replacements within shared context", () => {
    expect(changedLines("A", "A\nB")).toEqual({ before: "", after: "B" });
    expect(changedLines("A\nB", "A")).toEqual({ before: "B", after: "" });
    expect(changedLines("A\nB\nC", "A\nD\nC")).toEqual({ before: "B", after: "D" });
  });

  it("keeps a direct review in a mixed batch and rejects a fabricated empty questionnaire", () => {
    expect(requirementSurveyListSchema.parse(samples.map(row => row.survey))).toHaveLength(5);
    expect(requirementSurveySchema.safeParse({ ...samples[0].survey, surveyId: "other" }).success).toBe(false);
    expect(requirementSurveySchema.safeParse({ ...samples[0].survey, status: "open", answers: null, resolvedAtUnixMs: null }).success).toBe(false);
  });

  it("requires the Host evidence link when a sibling opens the canonical proposal", () => {
    const { item, survey, plan } = samples[1];
    const status = { status: "completed_without_reply", markdown: null };
    const snapshot = { surveyId: survey.surveyId, surveyVersion: survey.version, plan, item, planFollowUp: status, followUp: status, sourceTeamRoute: null };
    expect(requirementSurveyFollowUpSnapshotSchema.safeParse(snapshot).success).toBe(true);
    expect(requirementSurveyFollowUpSnapshotSchema.safeParse({ ...snapshot, item: { ...item, evidence_ids: [survey.surveyId] } }).success).toBe(false);
    expect(reviewable({ ...item, confirmation_effect: "busy" })).toBe(false);
    expect(reviewable({ ...item, phase: "history" })).toBe(false);
  });

  it("confirms a waiting main-chat review with the exact binding only once", async () => {
    const { item, survey, plan } = samples[2];
    const status = { status: "waiting_for_input" as const, markdown: null };
    const port = setup(2, { loadFollowUp: vi.fn(async () => ({
      surveyId: survey.surveyId, surveyVersion: survey.version, plan, item, planFollowUp: status, followUp: status, sourceTeamRoute: null,
    })) });
    const state = useRequirementSurveyFollowUpStore.getState();
    await state.activate(port, "user", survey);
    expect(await Promise.all([state.confirm(port), state.confirm(port)])).toEqual([true, false]);
    expect(port.confirmPlan).toHaveBeenCalledExactlyOnceWith("user", survey.projectId, survey.surveyId, 1, item);
    expect(await screen.findByText("第 1 版待确认")).toBeVisible();
  });

  it("opens a zero-question plan without a form and sends revision feedback without confirming", async () => {
    const port = setup(0);
    expect(await screen.findByText("只保存本版，暂不开发。")).toBeVisible();
    expect(screen.queryByRole("button", { name: "提交回答" })).toBeNull();
    fireEvent.click(screen.getByText("提出修改"));
    fireEvent.change(screen.getByLabelText("修改意见"), { target: { value: "只覆盖本地" } });
    fireEvent.click(screen.getByText("提交修改意见"));
    expect(port.revise).toHaveBeenCalledWith("user", samples[0].item, "chat-direct", "只覆盖本地");
    expect(port.confirmPlan).not.toHaveBeenCalled();
    await screen.findByText("第 1 版待确认");
  });

  it("preserves drafts across close, invalidates version and owner changes and only collects answers", async () => {
    const { survey } = samples[3];
    const port = setup(3);
    const input = await screen.findByRole("textbox");
    fireEvent.change(input, { target: { value: "demo" } });
    fireEvent.click(screen.getByLabelText("关闭"));
    act(() => openRequirements({ survey_id: survey.surveyId }));
    expect(await screen.findByRole("textbox")).toHaveValue("demo");
    expect(requirementDraft("another", survey)).toBeUndefined();
    fireEvent.click(screen.getByRole("button", { name: "提交回答" }));
    await waitFor(() => expect(port.resolveProjectRequirementSurvey).toHaveBeenCalledWith("user", "project-1", "published", 1, { goal: "demo" }));
    expect(port.confirmPlan).not.toHaveBeenCalled();
    expect(port.loadFollowUp).not.toHaveBeenCalled();
    requirementDraft("user", survey, { goal: "old" });
    expect(requirementDraft("user", { ...survey, version: 2 })).toBeUndefined();
    resetRequirements("another");
    expect(useRequirementNavigation.getState().drafts.size).toBe(0);
  });

  it("uses metadata and role instead of parsing assistant prose", () => {
    const content = { type: "requirement_survey_status", status: "open" };
    const metadata = { kind: content.type, survey_id: "s" };
    expect(requirementAction({ role: "assistant", content, metadata })).toBe("s");
    expect(requirementAction({ role: "user", content, metadata })).toBeUndefined();
    expect(requirementAction({ role: "assistant", content: "待你确认", metadata })).toBeUndefined();
  });
});
