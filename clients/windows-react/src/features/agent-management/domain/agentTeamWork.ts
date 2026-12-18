import { z } from "zod";

export const agentTeamTodoExecutionContractSchema = z
  .object({
    objective: z.string().trim().min(1).max(8_000),
    scope: z.string().max(16_000),
    expectedOutputs: z.array(z.string().trim().min(1).max(4_000)).min(1).max(64),
    acceptanceCriteria: z.array(z.string().trim().min(1).max(4_000)).min(1).max(64),
    constraints: z.array(z.string().trim().min(1).max(4_000)).max(64),
  })
  .strict();

export const agentTeamTodoExecutionPlanSchema = z
  .object({
    requiresExecution: z.boolean(),
    builtinCapabilities: z
      .array(
        z.enum([
          "project_read",
          "project_write",
          "terminal",
          "requirement_survey_read",
          "requirement_survey_write",
        ]),
      )
      .max(5),
    plugins: z
      .array(
        z
          .object({
            pluginId: z.string().trim().min(1).max(512),
            componentKey: z.string().trim().min(1).max(512),
            displayName: z.string().trim().min(1).max(240),
            reason: z.string().max(1_000),
          })
          .strict(),
      )
      .max(32),
    selectionRevision: z.string().trim().min(1).max(512),
    selectedAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((plan, context) => {
    if (new Set(plan.builtinCapabilities).size !== plan.builtinCapabilities.length) {
      context.addIssue({ code: "custom", message: "团队任务内建能力不能重复。", path: ["builtinCapabilities"] });
    }
    if (!plan.requiresExecution && plan.builtinCapabilities.some((capability) => capability !== "project_read")) {
      context.addIssue({
        code: "custom",
        message: "非执行任务不能申请执行型内建能力。",
        path: ["builtinCapabilities"],
      });
    }
    if (plan.builtinCapabilities.includes("project_write") && !plan.builtinCapabilities.includes("project_read")) {
      context.addIssue({
        code: "custom",
        message: "项目写入能力必须同时包含项目读取能力。",
        path: ["builtinCapabilities"],
      });
    }
    if (
      plan.builtinCapabilities.includes("requirement_survey_write") &&
      !plan.builtinCapabilities.includes("requirement_survey_read")
    ) {
      context.addIssue({
        code: "custom",
        message: "需求调研写入能力必须同时包含需求调研读取能力。",
        path: ["builtinCapabilities"],
      });
    }
  });

export const agentTeamTodoSchema = z
  .object({
    id: z.string().trim().min(1).max(512),
    agentId: z.string().trim().min(1).max(512),
    agentName: z.string().trim().min(1).max(120),
    teamId: z.string().uuid(),
    sourceRoomId: z.string().trim().min(1).max(512).nullable(),
    sourceMessageId: z.string().trim().min(1).max(512).nullable(),
    title: z.string().trim().min(1).max(500),
    detail: z.string().max(16_000),
    priority: z.number().int().min(0).max(100),
    sortOrder: z.number().int().nonnegative(),
    status: z.enum(["pending", "in_progress", "blocked", "completed", "cancelled"]),
    blockedReason: z.string().max(8_000),
    result: z.string().max(16_000),
    executionContract: agentTeamTodoExecutionContractSchema,
    executionPlan: agentTeamTodoExecutionPlanSchema,
    dependencyIds: z.array(z.string().trim().min(1).max(512)).max(64),
    createdAtUnixMs: z.number().int().nonnegative(),
    updatedAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((todo, context) => {
    if (todo.updatedAtUnixMs < todo.createdAtUnixMs) {
      context.addIssue({
        code: "custom",
        message: "团队任务更新时间不能早于创建时间。",
        path: ["updatedAtUnixMs"],
      });
    }
    if (todo.dependencyIds.includes(todo.id) || new Set(todo.dependencyIds).size !== todo.dependencyIds.length) {
      context.addIssue({ code: "custom", message: "团队任务依赖不能重复或指向自身。", path: ["dependencyIds"] });
    }
  });

export const agentTeamTodoListSchema = z
  .array(agentTeamTodoSchema)
  .max(1_000)
  .superRefine((todos, context) => {
    const ids = new Set<string>();
    todos.forEach((todo, index) => {
      if (ids.has(todo.id)) {
        context.addIssue({ code: "custom", message: "团队任务不能重复。", path: [index, "id"] });
      }
      ids.add(todo.id);
    });
  });

export const agentTeamTodoProgressSchema = z
  .object({
    sequence: z.number().int().positive(),
    runId: z.string().trim().min(1).max(512).nullable(),
    kind: z.enum(["started", "progress", "blocked", "completed", "cancelled"]),
    stage: z.string().max(240),
    detail: z.string().max(16_000),
    createdAtUnixMs: z.number().int().nonnegative(),
  })
  .strict();

export const agentTeamTodoProgressListSchema = z
  .array(agentTeamTodoProgressSchema)
  .max(500)
  .superRefine((progress, context) => {
    for (let index = 1; index < progress.length; index += 1) {
      if (progress[index]!.sequence <= progress[index - 1]!.sequence) {
        context.addIssue({ code: "custom", message: "团队任务进度顺序无效。", path: [index, "sequence"] });
      }
    }
  });

export const agentTeamAssetCategorySchema = z.enum([
  "overview",
  "current_progress",
  "tech_stack",
  "architecture",
  "conventions",
  "decision",
  "reference",
]);

export const agentTeamAssetSchema = z
  .object({
    id: z.string().trim().min(1).max(512),
    teamId: z.string().uuid(),
    category: agentTeamAssetCategorySchema,
    title: z.string().trim().min(1).max(240),
    markdown: z.string().max(128_000),
    revision: z.number().int().positive(),
    status: z.enum(["active", "archived"]),
    createdByAgentId: z.string().trim().min(1).max(512).nullable(),
    updatedByAgentId: z.string().trim().min(1).max(512).nullable(),
    createdAtUnixMs: z.number().int().nonnegative(),
    updatedAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((asset, context) => {
    if (asset.updatedAtUnixMs < asset.createdAtUnixMs) {
      context.addIssue({
        code: "custom",
        message: "团队资产更新时间不能早于创建时间。",
        path: ["updatedAtUnixMs"],
      });
    }
  });

export const agentTeamAssetListSchema = z
  .array(agentTeamAssetSchema)
  .max(1_000)
  .superRefine((assets, context) => {
    const identities = new Set<string>();
    assets.forEach((asset, index) => {
      if (asset.status !== "active") {
        context.addIssue({ code: "custom", message: "活动资产列表不能包含已归档资产。", path: [index, "status"] });
      }
      if (identities.has(asset.id)) {
        context.addIssue({ code: "custom", message: "团队共享资产不能重复。", path: [index, "id"] });
      }
      identities.add(asset.id);
    });
  });

export const agentTeamAssetUpdateSuggestionSchema = z
  .object({
    category: agentTeamAssetCategorySchema,
    title: z.string().trim().min(1).max(240),
    markdown: z.string().min(1).max(128_000),
    rationale: z.string().trim().min(1).max(4_000),
  })
  .strict();

export const agentTeamAssetReviewSchema = z
  .object({
    id: z.string().trim().min(1).max(512),
    teamId: z.string().uuid(),
    todoId: z.string().trim().min(1).max(512),
    todoTitle: z.string().trim().min(1).max(500),
    sourceAgentId: z.string().trim().min(1).max(512),
    sourceAgentName: z.string().trim().min(1).max(120),
    suggestion: agentTeamAssetUpdateSuggestionSchema,
    status: z.enum(["pending", "applied", "rejected"]),
    resolvedAssetId: z.string().trim().min(1).max(512).nullable(),
    resolvedAssetRevision: z.number().int().positive().nullable(),
    reviewedByAgentId: z.string().trim().min(1).max(512).nullable(),
    reviewReason: z.string().max(4_000),
    createdAtUnixMs: z.number().int().nonnegative(),
    updatedAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((review, context) => {
    if (review.updatedAtUnixMs < review.createdAtUnixMs) {
      context.addIssue({ code: "custom", message: "团队资产审核更新时间无效。", path: ["updatedAtUnixMs"] });
    }
    const pending =
      review.status === "pending" &&
      review.resolvedAssetId == null &&
      review.resolvedAssetRevision == null &&
      review.reviewedByAgentId == null &&
      review.reviewReason === "";
    const applied =
      review.status === "applied" &&
      review.resolvedAssetId != null &&
      review.resolvedAssetRevision != null &&
      review.reviewedByAgentId != null;
    const rejected =
      review.status === "rejected" &&
      review.resolvedAssetId == null &&
      review.resolvedAssetRevision == null &&
      review.reviewedByAgentId != null &&
      review.reviewReason.trim().length > 0;
    if (!pending && !applied && !rejected) {
      context.addIssue({ code: "custom", message: "团队资产审核状态不一致。", path: ["status"] });
    }
  });

export const agentTeamAssetReviewListSchema = z
  .array(agentTeamAssetReviewSchema)
  .max(500)
  .superRefine((reviews, context) => {
    const identities = new Set<string>();
    reviews.forEach((review, index) => {
      if (review.status !== "pending") {
        context.addIssue({ code: "custom", message: "待审核列表不能包含已处理记录。", path: [index, "status"] });
      }
      if (identities.has(review.id)) {
        context.addIssue({ code: "custom", message: "团队资产审核不能重复。", path: [index, "id"] });
      }
      identities.add(review.id);
    });
  });

export const agentTeamAssetRevisionSchema = z
  .object({
    assetId: z.string().trim().min(1).max(512),
    revision: z.number().int().positive(),
    title: z.string().trim().min(1).max(240),
    markdown: z.string().max(128_000),
    editorAgentId: z.string().trim().min(1).max(512).nullable(),
    createdAtUnixMs: z.number().int().nonnegative(),
  })
  .strict();

export const agentTeamAssetRevisionListSchema = z
  .array(agentTeamAssetRevisionSchema)
  .max(500)
  .superRefine((revisions, context) => {
    const identities = new Set<number>();
    revisions.forEach((revision, index) => {
      if (identities.has(revision.revision)) {
        context.addIssue({ code: "custom", message: "团队资产版本不能重复。", path: [index, "revision"] });
      }
      identities.add(revision.revision);
      if (index > 0 && revisions[index - 1]!.revision <= revision.revision) {
        context.addIssue({ code: "custom", message: "团队资产版本必须按新到旧排列。", path: [index, "revision"] });
      }
    });
  });

export const agentProjectMilestoneSchema = z
  .object({
    id: z.string().trim().min(1).max(512),
    title: z.string().trim().min(1).max(240),
    detail: z.string().max(8_000),
    status: z.enum(["pending", "in_progress", "blocked", "completed"]),
    progressPercent: z.number().int().min(0).max(100),
    acceptanceCriteria: z.array(z.string().trim().min(1).max(2_000)).max(32),
    linkedTodoIds: z.array(z.string().trim().min(1).max(512)).max(128),
    targetAtUnixMs: z.number().int().nonnegative().nullable(),
  })
  .strict()
  .superRefine((milestone, context) => {
    if (new Set(milestone.linkedTodoIds).size !== milestone.linkedTodoIds.length) {
      context.addIssue({ code: "custom", message: "里程碑关联任务不能重复。", path: ["linkedTodoIds"] });
    }
  });

export const agentProjectIssueSchema = z
  .object({
    id: z.string().trim().min(1).max(512),
    title: z.string().trim().min(1).max(240),
    detail: z.string().max(8_000),
    requestedAction: z.string().trim().min(1).max(4_000),
    severity: z.enum(["info", "warning", "critical"]),
    owner: z.enum(["human", "agent", "external"]),
    relatedTodoId: z.string().trim().min(1).max(512).nullable(),
  })
  .strict();

export const agentProjectDashboardSchema = z
  .object({
    teamId: z.string().uuid(),
    phase: z.string().trim().min(1).max(240),
    health: z.enum(["on_track", "at_risk", "blocked", "completed"]),
    summary: z.string().trim().min(1).max(16_000),
    nextSteps: z.array(z.string().trim().min(1).max(2_000)).max(32),
    milestones: z.array(agentProjectMilestoneSchema).max(64),
    issues: z.array(agentProjectIssueSchema).max(64),
    revision: z.number().int().positive(),
    updatedByAgentId: z.string().trim().min(1).max(512),
    updatedAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((dashboard, context) => {
    const milestoneIds = dashboard.milestones.map((milestone) => milestone.id);
    const issueIds = dashboard.issues.map((issue) => issue.id);
    if (new Set(milestoneIds).size !== milestoneIds.length) {
      context.addIssue({ code: "custom", message: "项目总览里程碑不能重复。", path: ["milestones"] });
    }
    if (new Set(issueIds).size !== issueIds.length) {
      context.addIssue({ code: "custom", message: "项目总览问题不能重复。", path: ["issues"] });
    }
  });

export const agentProjectDashboardSnapshotSchema = z
  .object({
    dashboard: agentProjectDashboardSchema.nullable(),
    pendingApprovalCount: z.number().int().nonnegative(),
  })
  .strict();

export const agentProjectManagerBriefMaximumLength = 800;

const agentProjectManagerBriefSegmenter =
  typeof Intl.Segmenter === "function" ? new Intl.Segmenter("zh-Hans", { granularity: "grapheme" }) : null;

export function isLegacyAgentProjectManagerBrief(summary: string): boolean {
  let characterCount = 0;
  const characters = agentProjectManagerBriefSegmenter?.segment(summary) ?? Array.from(summary);
  for (const _character of characters) {
    characterCount += 1;
    if (characterCount > agentProjectManagerBriefMaximumLength) return true;
  }
  return false;
}
