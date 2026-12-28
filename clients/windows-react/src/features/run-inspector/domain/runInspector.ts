import { z } from "zod";
import {
  messageTaskGraphSchema,
  taskDisplayStatusSchema,
} from "../../../contracts/conversationRunContract";

export const runInspectorGraphSchema = messageTaskGraphSchema.extend({
  preferred_task_id: z.string().min(1).nullish(),
  has_active_tasks: z.boolean(),
  nodes: z.array(messageTaskGraphSchema.shape.nodes.element.extend({
    display_status: taskDisplayStatusSchema,
  })),
});

export type RunInspectorGraph = z.infer<typeof runInspectorGraphSchema>;
const graphSummarySchema = z.object({
  preferred_task_id: z.string().min(1).nullable(),
  display_statuses: z.array(taskDisplayStatusSchema),
  run_ids: z.array(z.string().min(1)),
  task_turn_ids: z.array(z.string().min(1)),
  refresh_policy: messageTaskGraphSchema.shape.refresh_policy.unwrap(),
}).transform((summary) => ({ ...summary, has_active_tasks: summary.refresh_policy.has_active_tasks }));

// Older v53 Hosts and a sheet that is already open supply a complete graph.
export const runInspectorPreviewSchema = z.union([graphSummarySchema, runInspectorGraphSchema]);
export type RunInspectorPreview = z.infer<typeof runInspectorPreviewSchema>;
export type RunInspectorSection = "detail" | "process" | "capabilities" | "run";

export const taskCapabilityUsageSchema = z.object({
  version: z.number().int().positive(),
  plugins: z.array(z.object({
    id: z.string().min(1),
    key: z.string().min(1),
    component_key: z.string().nullable(),
    display_name: z.string().min(1),
    call_count: z.number().int().nonnegative(),
    status: z.string().min(1),
  })),
  tools: z.array(z.object({
    name: z.string().min(1),
    display_name: z.string().min(1),
    route: z.string().min(1),
    plugin_id: z.string().nullable(),
    plugin_name: z.string().nullable(),
    status: z.string().min(1),
    call_count: z.number().int().nonnegative(),
    latest_at_unix_ms: z.number().nonnegative(),
  })),
});

export const taskAcceptanceSchema = z.object({
  checks: z.array(z.object({
    criterion_index: z.number().int().nonnegative(),
    criterion: z.string(),
    status: z.enum(["pending", "in_progress", "passed", "failed", "not_verified", "blocked", "not_applicable"]),
    evidence: z.string(),
  })),
  passed: z.number().int().nonnegative(),
  applicable: z.number().int().nonnegative(),
});

export const runInspectorProcessEntrySchema = z.object({
  kind: z.enum(["append", "replace", "checkpoint", "inspection_requested"]).optional(),
  id: z.string().min(1),
  heading: z.string().nullable(),
  content: z.string().min(1),
  createdAtUnixMs: z.number().int().nonnegative(),
});

export const runInspectorRunSchema = z.object({
  runId: z.string().min(1),
  taskId: z.string().min(1),
  status: z.string().min(1),
  iteration: z.number().int().nonnegative(),
  maxIterations: z.number().int().positive(),
  resultSummary: z.string().nullable(),
  reportContent: z.string().nullable(),
  errorMessage: z.string().nullable(),
  createdAtUnixMs: z.number().int().nonnegative(),
  updatedAtUnixMs: z.number().int().nonnegative(),
  finishedAtUnixMs: z.number().int().nonnegative().nullable(),
});

export const taskInspectorDetailSchema = z.object({
  task: z.object({
    taskId: z.string().min(1),
    title: z.string().min(1),
    status: z.string().min(1),
    presentationStatus: taskDisplayStatusSchema,
    writeLockBlocker: z.object({
      task_id: z.string().min(1),
      title: z.string(),
      paused: z.boolean(),
      can_start_without_terminal: z.boolean(),
    }).nullable(),
    canRetry: z.boolean(),
    canCancel: z.boolean(),
    canForceRestart: z.boolean(),
    version: z.number().int().positive(),
    description: z.string().nullable(),
    objective: z.string().nullable(),
    resultSummary: z.string().nullable(),
    frozenPlan: z.object({
      plan_id: z.string().min(1), source_survey_id: z.string().min(1), title: z.string(),
      revision: z.number().int().positive(), markdown: z.string().min(1), confirmed_at_unix_ms: z.number().int(),
    }).nullish(),
    processEntries: z.array(runInspectorProcessEntrySchema),
    acceptance: taskAcceptanceSchema.optional(),
    lastRunId: z.string().min(1).nullable(),
    modelConfigRef: z.string().min(1),
    thinkingLevel: z.string().nullable(),
    capabilityUsage: taskCapabilityUsageSchema.nullable().optional(),
    createdAtUnixMs: z.number().int().nonnegative(),
    updatedAtUnixMs: z.number().int().nonnegative(),
  }),
  run: runInspectorRunSchema.nullable(),
});

export const taskInspectorSnapshotSchema = z.object({
  graph: runInspectorGraphSchema,
  selectedTaskId: z.string().min(1),
  detail: taskInspectorDetailSchema.nullable(),
  error: z.string().nullable(),
}).refine(({ graph, selectedTaskId, detail, error }) => {
  const node = graph.nodes.find(({ task }) => task.task_id === selectedTaskId);
  if (!node) return false;
  if (!detail) return Boolean(error);
  const runId = node.task.active_run_id ?? node.task.terminal_run_id ?? null;
  return !error && detail.task.taskId === selectedTaskId && detail.task.version === node.task.version
    && detail.task.lastRunId === runId && (detail.run === null
      || (detail.run.taskId === selectedTaskId && detail.run.runId === runId));
}, "任务详情与当前任务图不一致。");

export type TaskInspectorSnapshot = z.infer<typeof taskInspectorSnapshotSchema>;

export const runInspectorDetailSchema = z.object({
  run: runInspectorRunSchema,
  events: z.array(z.object({
    cursor: z.number().int().nonnegative(),
    eventId: z.string().min(1),
    eventType: z.string().min(1),
    summary: z.string().nullable(),
    status: z.string().nullable(),
    createdAtUnixMs: z.number().int().nonnegative(),
  })),
  toolCalls: z.array(z.object({
    callId: z.string().min(1),
    toolName: z.string().min(1),
    displayName: z.string().min(1),
    route: z.string().nullable(),
    status: z.string().min(1),
    resultSizeBytes: z.number().int().nonnegative().nullable(),
  })).optional(),
  eventsHasMore: z.boolean(),
  nextOffset: z.number().int().nonnegative(),
});

export const taskMutationReceiptSchema = z.object({
  taskId: z.string().min(1),
  status: z.string().min(1),
  activeRunId: z.string().min(1).nullable(),
  version: z.number().int().positive(),
});

export type TaskInspectorDetail = z.infer<typeof taskInspectorDetailSchema>;
export type RunInspectorDetail = z.infer<typeof runInspectorDetailSchema>;
export type TaskMutationReceipt = z.infer<typeof taskMutationReceiptSchema>;

const taskTimelinePriority = [
  "waiting_confirmation",
  "reviewing_followup",
  "result_blocked",
  "dependency_delivery_blocked",
  "dependency_blocked",
  "blocked",
  "execution_failed",
  "acceptance_failed",
  "evidence_incomplete",
  "failed",
  "waiting_project_lock",
  "running",
  "queued",
  "ready",
  "pending",
  "succeeded",
  "acceptance_passed",
  "cancelled",
] as const;

export function primaryTaskDisplayStatus(graph: RunInspectorPreview) {
  const statuses = new Set("display_statuses" in graph
    ? graph.display_statuses
    : graph.nodes.map(({ display_status: status }) => normalizedTaskStatus(status)));
  return taskTimelinePriority.find((status) => statuses.has(status)) ?? null;
}

export function normalizedTaskStatus(status: string) {
  return status.trim().toLowerCase();
}

export function isTaskExecutionActive(status: string) {
  return ["queued", "running", "reviewing_followup", "waiting_confirmation"]
    .includes(normalizedTaskStatus(status));
}

export function taskExecutionPendingMessage(status: string) {
  switch (normalizedTaskStatus(status)) {
    case "reviewing_followup":
      return "后续执行已暂停，正在审查追加要求。";
    case "waiting_confirmation":
      return "后续执行已暂停，等待你确认要求。";
    default:
      return "本次运行仍在执行，模型输出将在完成后显示。";
  }
}

export function isTaskAttentionStatus(status: string) {
  return ["reviewing_followup", "waiting_confirmation", "waiting_project_lock"].includes(normalizedTaskStatus(status));
}
