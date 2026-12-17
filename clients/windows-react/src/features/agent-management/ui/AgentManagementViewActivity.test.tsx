import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { useAgentManagementStore } from "../application/agentManagementStore";
import { useAgentSkillManagementStore } from "../application/agentSkillManagementStore";
import { useAgentTeamConversationStore } from "../application/agentTeamConversationStore";
import { useAgentTeamRunStore } from "../application/agentTeamRunStore";
import { useAgentTeamStore } from "../application/agentTeamStore";
import { useAgentTeamTodoStore } from "../application/agentTeamTodoStore";
import { AgentManagementView } from "./AgentManagementView";

import { renderView, activityItem, stubPort } from "./AgentManagementViewFixtures";
vi.mock("../../conversation-history/ui/ConversationHistoryView", () => ({
  ConversationHistoryView: ({ agentBound, assistantName }: { agentBound?: boolean; assistantName: string }) => (
    <div data-testid="agent-conversation-history" data-agent-bound={String(agentBound)} data-assistant-name={assistantName} />
  ),
}));

describe("AgentManagementView", () => {
  beforeEach(() => useAgentManagementStore.getState().reset());
  beforeEach(() => useAgentSkillManagementStore.getState().reset());
  beforeEach(() => useAgentTeamStore.getState().reset());
  beforeEach(() => useAgentTeamConversationStore.getState().reset());
  beforeEach(() => useAgentTeamRunStore.getState().reset());
  beforeEach(() => useAgentTeamTodoStore.getState().reset());
  afterEach(cleanup);

  it("shows the newest persisted Todo execution record before older history", async () => {
    const team = {
      id: "11111111-1111-4111-8111-111111111111", projectId: "project-1",
      name: "Alpha Agent 团队", goal: "交付 Alpha", defaultAgentId: "agent-1",
      projectManagerAgentId: "agent-1", memberCount: 1, createdAtUnixMs: 10, updatedAtUnixMs: 20,
    };
    const detail = {
      team,
      members: [{ agentId: "agent-1", role: "界面设计师", responsibility: "负责产品界面", joinedAtUnixMs: 20 }],
    };
    const todo = {
      id: "todo-1", agentId: "agent-1", agentName: "界面设计师", teamId: team.id,
      sourceRoomId: team.id, sourceMessageId: "message-1", title: "实现任务面板", detail: "展示真实执行进度",
      priority: 90, sortOrder: 0, status: "in_progress" as const, blockedReason: "", result: "",
      executionContract: {
        objective: "实现任务面板", scope: "Windows React", expectedOutputs: ["任务面板"],
        acceptanceCriteria: ["展示最新记录"], constraints: [],
      },
      executionPlan: {
        requiresExecution: true, builtinCapabilities: ["project_read" as const], plugins: [],
        selectionRevision: "windows-v1", selectedAtUnixMs: 20,
      },
      dependencyIds: [], createdAtUnixMs: 20, updatedAtUnixMs: 40,
    };
    const listTeamTodoProgress = vi.fn(async () => [
      { sequence: 1, runId: "run-1", kind: "started" as const, stage: "准备", detail: "开始读取代码", createdAtUnixMs: 30 },
      { sequence: 2, runId: "run-1", kind: "progress" as const, stage: "实现", detail: "最新：已经完成数据接入", createdAtUnixMs: 40 },
    ]);
    const port = stubPort({
      listTeams: vi.fn(async () => [team]),
      loadTeam: vi.fn(async () => detail),
      listTeamTodos: vi.fn(async () => [todo]),
      listTeamTodoProgress,
      createTeamTodo: vi.fn(), updateTeamTodo: vi.fn(), reorderTeamTodos: vi.fn(),
      cancelTeamTodo: vi.fn(), dispatchNextTeamDelivery: vi.fn(async () => null),
      loadTeamRuns: vi.fn(async () => ({
        teamId: team.id, messageCount: 0, pendingDeliveryCount: 0, runningDeliveryCount: 1,
        completedDeliveryCount: 0, failedDeliveryCount: 0, cancelledDeliveryCount: 0, runs: [],
      })),
    });
    renderView(port);
    await screen.findByText("界面设计师");
    fireEvent.click(await screen.findByRole("button", { name: "Alpha Agent 团队" }));
    fireEvent.click(await screen.findByRole("button", { name: "任务" }));

    expect(await screen.findByRole("region", { name: "团队交付概览" })).toBeVisible();
    expect(screen.getByText("项目文件交付")).toBeVisible();
    expect(screen.queryByRole("button", { name: "新建任务" })).not.toBeInTheDocument();
    expect(await screen.findByText("最新：已经完成数据接入")).toBeVisible();
    expect(listTeamTodoProgress).toHaveBeenCalledWith("owner-1", team.id, "todo-1", 100);
    expect(screen.queryByText("开始读取代码")).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "查看全部 2 条" }));
    expect(await screen.findByText("开始读取代码")).toBeVisible();
    expect(screen.getByText("任务授权")).toBeVisible();
    expect(screen.getByText("独立执行环境")).toBeVisible();
    expect(screen.getByText("Windows React")).toBeVisible();
  });

  it("opens the exact team Todo from a requirement-survey return route", async () => {
    const team = {
      id: "11111111-1111-4111-8111-111111111111", projectId: "project-1",
      name: "Alpha Agent 团队", goal: "交付 Alpha", defaultAgentId: "agent-1",
      projectManagerAgentId: "agent-1", memberCount: 1, createdAtUnixMs: 10, updatedAtUnixMs: 20,
    };
    const detail = {
      team,
      members: [{ agentId: "agent-1", role: "界面设计师", responsibility: "负责产品界面", joinedAtUnixMs: 20 }],
    };
    const todo = {
      id: "todo-survey", agentId: "agent-1", agentName: "界面设计师", teamId: team.id,
      sourceRoomId: team.id, sourceMessageId: "message-1", title: "完成团队需求调研", detail: "保存方案",
      priority: 90, sortOrder: 0, status: "completed" as const, blockedReason: "", result: "方案已确认",
      executionContract: {
        objective: "完成团队需求调研", scope: "Windows React", expectedOutputs: ["需求方案"],
        acceptanceCriteria: ["可返回原任务"], constraints: [],
      },
      executionPlan: {
        requiresExecution: true,
        builtinCapabilities: ["requirement_survey_read" as const, "requirement_survey_write" as const],
        plugins: [], selectionRevision: "requirement-survey-v1", selectedAtUnixMs: 20,
      },
      dependencyIds: [], createdAtUnixMs: 20, updatedAtUnixMs: 40,
    };
    const onNavigationHandled = vi.fn();
    const port = stubPort({
      listTeams: vi.fn(async () => [team]),
      loadTeam: vi.fn(async () => detail),
      listTeamTodos: vi.fn(async () => [todo]),
      listTeamTodoProgress: vi.fn(async () => []),
      dispatchNextTeamDelivery: vi.fn(async () => null),
      loadTeamRuns: vi.fn(async () => ({
        teamId: team.id, messageCount: 0, pendingDeliveryCount: 0, runningDeliveryCount: 0,
        completedDeliveryCount: 1, failedDeliveryCount: 0, cancelledDeliveryCount: 0, runs: [],
      })),
    });
    render(
      <AgentManagementView
        navigationTarget={{ roomId: team.id, todoId: todo.id, requestId: 7 }}
        onNavigationHandled={onNavigationHandled}
        ownerUserId="owner-1"
        port={port}
        projects={[{ id: "project-1", title: "Alpha" }]}
      />,
    );

    const workspace = await screen.findByRole("region", { name: "Agent 团队任务" });
    expect(within(workspace).getAllByText("完成团队需求调研")[0]).toBeVisible();
    expect(within(workspace).getByText("任务授权")).toBeVisible();
    expect(within(workspace).getByText("需求调研读取")).toBeVisible();
    expect(within(workspace).getByText("requirement_survey_write")).toBeVisible();
    expect(onNavigationHandled).toHaveBeenCalledWith(7);
    expect(port.loadTeam).toHaveBeenCalledWith("owner-1", team.id);
    expect(port.listTeamTodos).toHaveBeenCalledWith("owner-1", team.id, true);
  });

  it("loads and edits revisioned team shared assets", async () => {
    const team = {
      id: "11111111-1111-4111-8111-111111111111", projectId: "project-1",
      name: "Alpha Agent 团队", goal: "交付 Alpha", defaultAgentId: "agent-1",
      projectManagerAgentId: null, memberCount: 1, createdAtUnixMs: 10, updatedAtUnixMs: 20,
    };
    const detail = {
      team,
      members: [{ agentId: "agent-1", role: "界面设计师", responsibility: "负责产品界面", joinedAtUnixMs: 20 }],
    };
    const asset = {
      id: "asset-1", teamId: team.id, category: "overview" as const, title: "项目概览",
      markdown: "# Alpha\n\n第一版", revision: 1, status: "active" as const,
      createdByAgentId: null, updatedByAgentId: null, createdAtUnixMs: 30, updatedAtUnixMs: 30,
    };
    const saveTeamAsset = vi.fn(async (_owner, _team, input) => ({
      ...asset, category: input.category, title: input.title,
      markdown: input.markdown, revision: 2, updatedAtUnixMs: 40,
    }));
    const port = stubPort({
      listTeams: vi.fn(async () => [team]),
      loadTeam: vi.fn(async () => detail),
      listTeamAssets: vi.fn(async () => [asset]),
      listTeamAssetReviews: vi.fn(async () => [{
        id: "asset-review-1", teamId: team.id, todoId: "todo-1", todoTitle: "完成架构验证",
        sourceAgentId: "agent-1", sourceAgentName: "界面设计师",
        suggestion: {
          category: "architecture" as const, title: "事件驱动架构",
          markdown: "采用事件驱动并保持幂等。", rationale: "集成测试已经验证。",
        },
        status: "pending" as const, resolvedAssetId: null, resolvedAssetRevision: null,
        reviewedByAgentId: null, reviewReason: "", createdAtUnixMs: 31, updatedAtUnixMs: 31,
      }]),
      saveTeamAsset,
      archiveTeamAsset: vi.fn(async () => ({ ...asset, revision: 2, status: "archived" as const })),
      listTeamAssetRevisions: vi.fn(async () => [{
        assetId: asset.id, revision: 1, title: asset.title, markdown: asset.markdown,
        editorAgentId: null, createdAtUnixMs: 30,
      }]),
    });
    render(
      <AgentManagementView
        ownerUserId="owner-1"
        port={port}
        projects={[{ id: "project-1", title: "Alpha" }]}
      />,
    );
    await screen.findByText("界面设计师");
    fireEvent.click(await screen.findByRole("button", { name: "Alpha Agent 团队" }));
    fireEvent.click(await screen.findByRole("button", { name: "共享资产" }));
    const workspace = await screen.findByRole("region", { name: "Agent 团队共享资产" });
    expect(within(workspace).getByRole("region", { name: "待审核共享资产建议" })).toBeVisible();
    expect(within(workspace).getByText("事件驱动架构")).toBeVisible();
    expect(within(workspace).getByText("来源任务：完成架构验证 · 提交 Agent：界面设计师")).toBeVisible();
    expect(within(workspace).getByText(/写入团队资产或给出事实理由明确拒绝/)).toBeVisible();
    expect(within(workspace).getAllByText("项目概览")[0]).toBeVisible();
    expect(within(workspace).getByText("1–1 / 1")).toBeVisible();
    fireEvent.click(within(workspace).getByRole("button", { name: "项目概览" }));
    expect(within(workspace).getByRole("heading", { name: "Alpha", level: 1 })).toBeVisible();
    fireEvent.click(within(workspace).getByRole("menuitem", { name: "编辑" }));
    const editor = await screen.findByRole("dialog", { name: "编辑共享资产" });
    fireEvent.change(within(editor).getByLabelText("标题"), { target: { value: "Alpha 项目概览" } });
    fireEvent.click(within(editor).getByRole("button", { name: "保存" }));
    await waitFor(() => expect(saveTeamAsset).toHaveBeenCalledWith("owner-1", team.id, {
      assetId: "asset-1", category: "overview", title: "Alpha 项目概览",
      markdown: "# Alpha\n\n第一版", expectedRevision: 1,
    }));
    expect(await within(workspace).findByText("Alpha 项目概览")).toBeVisible();
    fireEvent.click(within(workspace).getByRole("menuitem", { name: "版本历史" }));
    const history = await screen.findByRole("dialog", { name: "共享资产版本历史" });
    expect(within(history).getByText(/r1 · 你 ·/)).toBeVisible();
    expect(within(history).getByRole("heading", { name: "Alpha", level: 1 })).toBeVisible();
  });

  it("routes migrated team surveys to the global requirement-survey workspace", async () => {
    const team = {
      id: "11111111-1111-4111-8111-111111111111", projectId: "project-1",
      name: "Alpha Agent 团队", goal: "交付 Alpha", defaultAgentId: "agent-1",
      projectManagerAgentId: null, memberCount: 1, createdAtUnixMs: 10, updatedAtUnixMs: 20,
    };
    const detail = {
      team,
      members: [{ agentId: "agent-1", role: "界面设计师", responsibility: "负责产品界面", joinedAtUnixMs: 20 }],
    };
    const listProjectRequirementSurveys = vi.fn();
    const onOpenRequirementSurveys = vi.fn();
    const port = stubPort({
      listTeams: vi.fn(async () => [team]), loadTeam: vi.fn(async () => detail),
      listProjectRequirementSurveys,
    });
    render(
      <AgentManagementView
        onOpenRequirementSurveys={onOpenRequirementSurveys}
        ownerUserId="owner-1"
        port={port}
        projects={[{ id: "project-1", title: "Alpha" }]}
      />,
    );
    await screen.findByText("界面设计师");
    fireEvent.click(await screen.findByRole("button", { name: "Alpha Agent 团队" }));
    fireEvent.click(await screen.findByRole("button", { name: "需求调研" }));
    const workspace = await screen.findByRole("region", { name: "Agent 团队需求调研" });
    expect(within(workspace).getByText("项目需求调研")).toBeVisible();
    expect(within(workspace).getByText("团队发起的正式调研由 Local Agent Host 保存；提交后会恢复原团队 Todo 并继续整理方案。")).toBeVisible();
    fireEvent.click(within(workspace).getByRole("button", { name: "打开需求调研" }));
    expect(onOpenRequirementSurveys).toHaveBeenCalledTimes(1);
    expect(listProjectRequirementSurveys).not.toHaveBeenCalled();
  });

  it("selects an Agent and loads its existing private-chat activity without opening a conversation", async () => {
    const loadProfileActivity = vi.fn(async () => ({
      agentId: "agent-1",
      hasActiveDelivery: false,
      items: [],
    }));
    const port = stubPort({ loadProfileActivity });
    renderView(port);
    await screen.findByText("界面设计师");

    fireEvent.click(screen.getByText("界面设计师").closest("article")!);

    await waitFor(() => expect(loadProfileActivity).toHaveBeenCalledWith("owner-1", "agent-1"));
    expect(screen.getByRole("region", { name: "界面设计师 运行动态" })).toBeVisible();
    expect(screen.getByText("最近的私聊消息处理")).toBeVisible();
    expect(await screen.findByText("还没有私聊运行记录")).toBeVisible();
    expect(port.prepareConversation).toBeUndefined();
  });

  it("shows active profile Delivery and Run state", async () => {
    const port = stubPort({
      loadProfileActivity: vi.fn(async () => ({
        agentId: "agent-1",
        hasActiveDelivery: true,
        items: [activityItem("agent-1", "run-active", "running")],
      })),
    });
    renderView(port);
    await screen.findByText("界面设计师");
    fireEvent.click(screen.getByText("界面设计师").closest("article")!);

    expect(await screen.findByText("正在运行")).toBeVisible();
    expect(screen.getByText("Run 正在执行")).toBeVisible();
    expect(screen.getByText(/Run run-active/)).toBeVisible();
  });

});
