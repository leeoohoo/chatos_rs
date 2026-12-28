import { z } from "zod";

const id = z.string().min(1);
const version = z.number().int().positive();
const cursor = z.object({
  pending: z.boolean(), updated_at_unix_ms: z.number().int(), survey_id: id,
});
export const requirementItem = cursor.extend({
  project_resource_id: id, source_conversation_id: id, source_task_id: id.nullable(),
  team_id: id.nullable(), title: id, phase: id,
  plan_id: id.nullable(), plan_survey_id: id.nullable(), revision: version.nullable(),
  binding_version: version.nullable(), markdown_sha256: id.nullable(), can_revise: z.boolean(),
  resumed: z.boolean(), confirmation_effect: id.nullable(),
  evidence_ids: z.array(id),
  tasks: z.array(z.object({ task_id: id, title: id, revision: version, status: id })),
});
export const requirementPage = z.object({
  items: z.array(requirementItem).max(100),
  pending_count: z.number().int().nonnegative(), next_cursor: cursor.nullable(),
});
export type RequirementItem = z.infer<typeof requirementItem>;
export type RequirementCursor = z.infer<typeof cursor>;
export type RequirementScope = {
  pending_only?: boolean;
  include_removed?: boolean;
  survey_id?: string;
  project_resource_id?: string;
  source_conversation_id?: string;
  source_task_id?: string;
};

export function matchesScope(item: RequirementItem, scope: RequirementScope) {
  return (!scope.pending_only || item.pending)
    && (!scope.survey_id || scope.survey_id === item.survey_id)
    && (!scope.project_resource_id || scope.project_resource_id === item.project_resource_id)
    && (!scope.source_conversation_id || scope.source_conversation_id === item.source_conversation_id)
    && (!scope.source_task_id || scope.source_task_id === item.source_task_id);
}

export function reviewable(item: RequirementItem) {
  return item.phase === "review" && !!item.markdown_sha256 && !!item.binding_version
    && ["execute_plan", "deliver_plan", "continue"].includes(item.confirmation_effect ?? "");
}

export function describeItem(item: RequirementItem, english = false) {
  const labels: Record<string, [string, string]> = {
    answer: ["待补充", "Needs answers"], collect: ["待填写 · 仅收集", "Collect answers only"],
    review: ["第 " + item.revision + " 版待确认", "Review version " + item.revision],
    confirmed: ["第 " + item.revision + " 版已确认" + (item.resumed ? " · 原流程已恢复" : ""),
      "Version " + item.revision + " confirmed" + (item.resumed ? " · resumed" : "")],
    processing: ["已提交，正在整理", "Submitted · processing"], revising: ["正在修订", "Revising"],
    collected: ["已收集", "Collected"], submitted: ["已提交 · 暂无正式方案", "Submitted · no plan"],
    attention: ["请查看原任务", "Check the original task"], failed: ["处理失败", "Processing failed"],
    cancelled: ["已取消", "Cancelled"], expired: ["已失效", "Expired"], history: ["历史版本", "History"],
  };
  return (labels[item.phase] ?? labels.history)[english ? 1 : 0];
}

export function changedLines(previous: string, current: string) {
  const a = previous.split(/\r?\n/u);
  const b = current.split(/\r?\n/u);
  let start = 0;
  let end = 0;
  while (start < Math.min(a.length, b.length) && a[start] === b[start]) start++;
  while (end < Math.min(a.length, b.length) - start && a[a.length - end - 1] === b[b.length - end - 1]) end++;
  return { before: a.slice(start, a.length - end).join("\n"), after: b.slice(start, b.length - end).join("\n") };
}
