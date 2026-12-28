import { AgentTeamOverviewView } from "./AgentTeamOverviewView";
import { AgentTeamRunsView } from "./AgentTeamRunsView";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { useAgentManagementStore } from "../application/agentManagementStore";
import { useAgentTeamConversationStore } from "../application/agentTeamConversationStore";
import { useAgentTeamRunStore } from "../application/agentTeamRunStore";
import { useAgentTeamStore } from "../application/agentTeamStore";
import { useAgentTeamTodoStore } from "../application/agentTeamTodoStore";
import type { RunInspectorPort } from "../../run-inspector/ports/RunInspectorPort";
import type { ConversationAttachmentPort } from "../../conversation-attachments/ports/ConversationAttachmentPort";
import { AgentManagementView } from "./AgentManagementView";

import { stubPort, profile } from "./AgentManagementViewFixtures";
vi.mock("../../conversation-history/ui/ConversationHistoryView", () => ({
  ConversationHistoryView: ({ agentBound, assistantName }: { agentBound?: boolean; assistantName: string }) => (
    <div data-testid="agent-conversation-history" data-agent-bound={String(agentBound)} data-assistant-name={assistantName} />
  ),
}));

describe("AgentManagementView", () => {
  beforeEach(() => useAgentManagementStore.getState().reset());
  beforeEach(() => useAgentTeamStore.getState().reset());
  beforeEach(() => useAgentTeamConversationStore.getState().reset());
  beforeEach(() => useAgentTeamRunStore.getState().reset());
  beforeEach(() => useAgentTeamTodoStore.getState().reset());
  afterEach(cleanup);

  it("sends a team message with a native attachment and shows its real Delivery state", async () => {
    const team = {
      id: "11111111-1111-4111-8111-111111111111",
      projectId: "project-1",
      name: "Alpha Agent 团队",
      goal: "交付 Alpha",
      defaultAgentId: "agent-1",
      projectManagerAgentId: null,
      memberCount: 1,
      createdAtUnixMs: 10,
      updatedAtUnixMs: 20,
    };
    const detail = {
      team,
      members: [{
        agentId: "agent-1", role: "界面设计师", responsibility: "负责产品界面", joinedAtUnixMs: 20,
      }],
    };
    const attachment = {
      id: "attachment-1", name: "设计图.png", mimeType: "image/png",
      kind: "image" as const, origin: "file" as const, byteSize: 1_024,
      previewUrl: "chatos-attachment://localhost/a/b/c",
    };
    const message = {
      id: "message-1", senderKind: "human" as const, senderId: "owner-1",
      content: "开始实现", mentionedAgentIds: [], attachments: [{
        id: "stored-attachment-1", name: attachment.name, mimeType: attachment.mimeType,
        size: attachment.byteSize, kind: attachment.kind,
      }], createdAtUnixMs: 30,
    };
    const pending = {
      id: "delivery-1", messageId: message.id, targetAgentId: "agent-1",
      triggerKind: "default_agent" as const, status: "pending" as const,
      responseMessageId: null, lastError: null, createdAtUnixMs: 30, completedAtUnixMs: null,
    };
    const loadTeamConversation = vi.fn()
      .mockResolvedValueOnce({ teamId: team.id, messages: [], deliveries: [] })
      .mockResolvedValueOnce({ teamId: team.id, messages: [message], deliveries: [pending] })
      .mockResolvedValueOnce({
        teamId: team.id, messages: [message], deliveries: [{ ...pending, status: "running" as const }],
      });
    const queueTeamMessage = vi.fn(async () => ({
      messageId: message.id, teamId: team.id, createdAtUnixMs: 30,
      deliveries: [{
        deliveryId: pending.id, targetAgentId: "agent-1", triggerKind: "default_agent" as const,
      }],
    }));
    const dispatchNextTeamDelivery = vi.fn()
      .mockResolvedValueOnce(null)
      .mockResolvedValueOnce({
        deliveryId: pending.id, teamId: team.id, agentId: "agent-1", turnId: "turn-1", runId: "run-1",
      })
      .mockResolvedValueOnce(null);
    const port = stubPort({
      listTeams: vi.fn(async () => [team]),
      loadTeam: vi.fn(async () => detail),
      loadTeamConversation,
      queueTeamMessage,
      dispatchNextTeamDelivery,
      loadTeamMemberActivity: vi.fn(async () => ({
        roomId: team.id, agentId: "agent-1", conversationId: `agent-team-v2-${team.id}-agent-1`,
        conversationVersion: 1, hasActiveDelivery: false, items: [],
      })),
    });
    const attachmentPort = {
      activateScope: vi.fn(async () => undefined),
      deactivateScope: vi.fn(async () => undefined),
      pickFiles: vi.fn(async (scope) => ({ scope, attachments: [attachment], errors: [] })),
      importClipboard: vi.fn(),
      discard: vi.fn(async () => undefined),
      previewText: vi.fn(),
      loadPersisted: vi.fn(),
      previewPersistedText: vi.fn(),
      onStaged: vi.fn(async () => () => undefined),
      onDragState: vi.fn(async () => () => undefined),
    } satisfies ConversationAttachmentPort;
    render(
      <AgentManagementView
        attachmentPort={attachmentPort}
        ownerUserId="owner-1"
        port={port}
        projects={[{ id: "project-1", title: "Alpha" }, { id: "project-2", title: "Beta" }]}
      />,
    );
    await screen.findByText("界面设计师");
    fireEvent.click(await screen.findByRole("button", { name: "Alpha Agent 团队" }));
    expect(await screen.findByRole("region", { name: "群聊消息" })).toBeVisible();
    for (const name of ["总览", "任务", "交付中心", "共享资产", "运行"]) {
      expect(screen.queryByRole("button", { name })).not.toBeInTheDocument();
    }
    fireEvent.click(screen.getByRole("button", { name: "关联项目" }));
    expect(screen.getByText(/群成员仅收到项目名称/)).toBeVisible();
    fireEvent.click(screen.getByRole("menuitemcheckbox", { name: "Alpha" }));
    fireEvent.click(screen.getByRole("button", { name: "清空" }));
    expect(screen.getByRole("menuitemcheckbox", { name: "Alpha" })).toHaveAttribute("aria-checked", "false");
    for (const name of ["Alpha", "Beta"]) {
      fireEvent.click(screen.getByRole("menuitemcheckbox", { name }));
    }
    fireEvent.click(screen.getByRole("button", { name: "添加群聊附件" }));
    expect(await screen.findByText("设计图.png")).toBeVisible();
    fireEvent.change(screen.getByLabelText("输入群消息"), { target: { value: " 开始实现 " } });
    fireEvent.click(screen.getByRole("button", { name: "发送群聊消息" }));

    await waitFor(() => expect(queueTeamMessage).toHaveBeenCalledWith(
      "owner-1", team.id, "开始实现", [], [attachment.id], ["project-1", "project-2"],
    ));
    expect(await screen.findByText("开始实现")).toBeVisible();
    expect(await screen.findByText("界面设计师 · 正在回复")).toBeVisible();
    expect(screen.getByText("1.0 KB")).toBeVisible();
    expect(screen.getByLabelText("输入群消息")).toHaveValue("");
  });

  it("renders the persisted project dashboard with milestones, brief, and Human issues", async () => {
    const team = {
      id: "11111111-1111-4111-8111-111111111111", projectId: "project-1",
      name: "Alpha Agent 团队", goal: "交付 Alpha", defaultAgentId: "agent-1",
      projectManagerAgentId: "agent-1", memberCount: 1, createdAtUnixMs: 10, updatedAtUnixMs: 20,
    };
    const detail = {
      team,
      members: [{ agentId: "agent-1", role: "项目经理", responsibility: "负责交付", joinedAtUnixMs: 20 }],
    };
    const loadTeamDashboard = vi.fn(async () => ({
      dashboard: {
        teamId: team.id, phase: "实现与联调", health: "at_risk" as const,
        summary: "核心链路已完成，等待产品方向确认。", nextSteps: ["确认发布范围", "完成回归"],
        milestones: [{
          id: "milestone-1", title: "Windows 首版", detail: "完成原生打包",
          status: "in_progress" as const, progressPercent: 72, acceptanceCriteria: ["安装包可运行"],
          linkedTodoIds: [], targetAtUnixMs: null,
        }],
        issues: [{
          id: "issue-1", title: "确认发布范围", detail: "需要产品决策",
          requestedAction: "请确认是否包含自动更新", severity: "warning" as const,
          owner: "human" as const, relatedTodoId: null,
        }],
        revision: 3, updatedByAgentId: "agent-1", updatedAtUnixMs: 40,
      },
      pendingApprovalCount: 1,
    }));
    const port = stubPort({
      listProfiles: vi.fn(async () => [{ ...profile(), name: "项目经理" }]),
      listTeams: vi.fn(async () => [team]), loadTeam: vi.fn(async () => detail), loadTeamDashboard,
      listTeamTodos: vi.fn(async () => []),
      loadTeamRuns: vi.fn(async () => ({
        teamId: team.id, messageCount: 0, pendingDeliveryCount: 0, runningDeliveryCount: 0,
        completedDeliveryCount: 0, failedDeliveryCount: 0, cancelledDeliveryCount: 0, runs: [],
      })),
    });
    render(<section aria-label="Agent 团队总览"><AgentTeamOverviewView
      detail={detail} port={port} ownerUserId="owner-1" profiles={[profile()]} onOpen={vi.fn()} />
    </section>);
    const overview = await screen.findByRole("region", { name: "Agent 团队总览" });
    expect(await within(overview).findByText("实现与联调")).toBeVisible();
    expect(within(overview).getByText("有风险")).toBeVisible();
    expect(within(overview).getAllByText("Windows 首版")[0]).toBeVisible();
    expect(within(overview).getByText("核心链路已完成，等待产品方向确认。")).toBeVisible();
    expect(within(overview).getByText("1. 确认发布范围")).toBeVisible();
    expect(within(overview).getByText("请确认是否包含自动更新")).toBeVisible();
    expect(loadTeamDashboard).toHaveBeenCalledWith("owner-1", team.id);
  });

  it("collapses manager briefs longer than the macOS threshold and keeps next steps inside the disclosure", async () => {
    const team = {
      id: "11111111-1111-4111-8111-111111111111", projectId: "project-1",
      name: "Alpha Agent 团队", goal: "交付 Alpha", defaultAgentId: "agent-1",
      projectManagerAgentId: "agent-1", memberCount: 1, createdAtUnixMs: 10, updatedAtUnixMs: 20,
    };
    const detail = {
      team,
      members: [{ agentId: "agent-1", role: "项目经理", responsibility: "负责交付", joinedAtUnixMs: 20 }],
    };
    const longSummary = "历史技术记录".repeat(161);
    const port = stubPort({
      listProfiles: vi.fn(async () => [{ ...profile(), name: "项目经理" }]),
      listTeams: vi.fn(async () => [team]),
      loadTeam: vi.fn(async () => detail),
      loadTeamDashboard: vi.fn(async () => ({
        dashboard: {
          teamId: team.id, phase: "实现与联调", health: "on_track" as const,
          summary: longSummary, nextSteps: ["完成真实回归"], milestones: [], issues: [],
          revision: 4, updatedByAgentId: "agent-1", updatedAtUnixMs: 40,
        },
        pendingApprovalCount: 0,
      })),
      listTeamTodos: vi.fn(async () => []),
      loadTeamRuns: vi.fn(async () => ({
        teamId: team.id, messageCount: 0, pendingDeliveryCount: 0, runningDeliveryCount: 0,
        completedDeliveryCount: 0, failedDeliveryCount: 0, cancelledDeliveryCount: 0, runs: [],
      })),
    });
    render(<section aria-label="Agent 团队总览"><AgentTeamOverviewView
      detail={detail} port={port} ownerUserId="owner-1" profiles={[profile()]} onOpen={vi.fn()} />
    </section>);
    const overview = await screen.findByRole("region", { name: "Agent 团队总览" });

    expect(await within(overview).findByText("历史简报包含较多技术记录，已默认收起。最新状态请看当前阶段、里程碑和执行情况。")).toBeVisible();
    const expand = within(overview).getByRole("button", { name: "查看历史完整记录" });
    expect(expand).toHaveAttribute("aria-expanded", "false");
    expect(within(overview).queryByText(longSummary)).not.toBeInTheDocument();
    expect(within(overview).queryByText("1. 完成真实回归")).not.toBeInTheDocument();

    fireEvent.click(expand);
    expect(within(overview).getByText(longSummary)).toBeVisible();
    expect(within(overview).getByText("1. 完成真实回归")).toBeVisible();
    const collapse = within(overview).getByRole("button", { name: "收起历史完整记录" });
    expect(collapse).toHaveAttribute("aria-expanded", "true");

    fireEvent.click(collapse);
    expect(within(overview).queryByText(longSummary)).not.toBeInTheDocument();
    expect(within(overview).getByRole("button", { name: "查看历史完整记录" })).toHaveAttribute("aria-expanded", "false");
  });

  it("shows native team Run history and filters it by Agent", async () => {
    const team = {
      id: "11111111-1111-4111-8111-111111111111", projectId: "project-1",
      name: "Alpha Agent 团队", goal: "交付 Alpha", defaultAgentId: "agent-1",
      projectManagerAgentId: null, memberCount: 1, createdAtUnixMs: 10, updatedAtUnixMs: 20,
    };
    const detail = {
      team,
      members: [{ agentId: "agent-1", role: "界面设计师", responsibility: "负责产品界面", joinedAtUnixMs: 20 }],
    };
    const loadTeamRuns = vi.fn(async () => ({
      teamId: team.id,
      messageCount: 1,
      pendingDeliveryCount: 0,
      runningDeliveryCount: 0,
      completedDeliveryCount: 1,
      failedDeliveryCount: 0,
      cancelledDeliveryCount: 0,
      runs: [{
        deliveryId: "delivery-1", messageId: "message-1", agentId: "agent-1",
        lane: "manager" as const, triggerKind: "default_agent" as const,
        deliveryStatus: "completed" as const, runStatus: "succeeded" as const,
        turnId: "turn-1", runId: "run-team-1", responseMessageId: "answer-1", lastError: null,
        createdAtUnixMs: 30, updatedAtUnixMs: 40,
      }],
    }));
    const port = stubPort({
      listTeams: vi.fn(async () => [team]), loadTeam: vi.fn(async () => detail), loadTeamRuns,
    });
    let loadRunCount = 0;
    const loadRun = vi.fn(async () => {
      const status = loadRunCount++ === 0 ? "waiting_confirmation" : "succeeded";
      return {
      run: {
        runId: "run-team-1", taskId: "task-1", status, iteration: 2,
        maxIterations: 32, resultSummary: status === "succeeded" ? "已完成团队回复" : null, reportContent: null,
        errorMessage: null, createdAtUnixMs: 30, updatedAtUnixMs: 40, finishedAtUnixMs: status === "succeeded" ? 40 : null,
      },
      events: [{
        cursor: 1, eventId: "event-1", eventType: "run_completed",
        summary: "Run 已完成", status: "succeeded", createdAtUnixMs: 40,
      }],
      toolCalls: [{
        callId: "call-1", toolName: "capability_invoke", displayName: "调用 Plugin 工具",
        route: "plugin", status: "succeeded", resultSizeBytes: 128,
      }],
      eventsHasMore: false,
      nextOffset: 1,
      };
    });
    const runInspectorPort: RunInspectorPort = {
      loadGraph: vi.fn(), loadTask: vi.fn(), loadRun,
      retryTask: vi.fn(), cancelTask: vi.fn(), restartTask: vi.fn(), startWithoutTerminal: vi.fn(),
    };
    render(<section aria-label="Agent 团队总览"><AgentTeamOverviewView
      runInspectorPort={runInspectorPort} detail={detail} port={port} ownerUserId="owner-1" profiles={[profile()]} onOpen={vi.fn()} />
    </section>);
    const overview = await screen.findByRole("region", { name: "Agent 团队总览" });
    expect(overview).toBeVisible();
    expect(within(overview).getByText("当前阶段")).toBeVisible();
    expect(within(overview).getAllByText("交付 Alpha")[0]).toBeVisible();
    expect(within(overview).getByText("项目经理简报")).toBeVisible();
    expect(await within(overview).findByText("等待确认")).toBeVisible();
    expect(within(overview).getByText(/后续执行等待你的决定/)).toBeVisible();
    cleanup();
    const runs = (selected: string | null) => <section aria-label="Agent 团队运行">
      <AgentTeamRunsView detail={detail} ownerUserId="owner-1" port={port} profiles={[profile()]}
        runInspectorPort={runInspectorPort} selectedAgentId={selected} onSelectAgent={vi.fn()} />
    </section>;
    const runView = render(runs(null));

    await waitFor(() => expect(loadTeamRuns).toHaveBeenCalledWith("owner-1", team.id));
    expect(await screen.findByRole("region", { name: "Agent 团队运行" })).toBeVisible();
    expect(screen.getByText("团队全部运行")).toBeVisible();
    expect(await screen.findByText("默认 Agent · 1 条事件 · 2 次模型调用")).toBeVisible();
    expect(screen.getByText("已完成")).toBeVisible();
    runView.rerender(runs("agent-1"));
    expect(screen.getByText("界面设计师 的运行")).toBeVisible();
    expect(screen.getByText("通讯与任务执行彼此独立，可同时运行")).toBeVisible();
    expect(screen.getByRole("button", { name: "查看全部" })).toBeVisible();
    const runDetailTrigger = screen.getByRole("button", {
      name: "查看界面设计师的通讯运行详情，已完成，默认 Agent，Run run-team-1",
    });
    fireEvent.click(runDetailTrigger);
    expect(await screen.findByRole("dialog", { name: "团队 Run 检查器" })).toBeVisible();
    const closeRunDetail = screen.getByRole("button", { name: "完成" });
    await waitFor(() => expect(closeRunDetail).toHaveFocus());
    fireEvent.keyDown(document, { key: "Tab" });
    expect(closeRunDetail).toHaveFocus();
    fireEvent.keyDown(document, { key: "Tab", shiftKey: true });
    expect(closeRunDetail).toHaveFocus();
    await waitFor(() => expect(loadRun).toHaveBeenCalledWith("owner-1", "run-team-1", 0));
    expect(await screen.findByText("Run 已完成")).toBeVisible();
    expect(screen.getByText("已完成团队回复")).toBeVisible();
    expect(screen.getByText("工具调用")).toBeVisible();
    expect(screen.getByText("调用 Plugin 工具")).toBeVisible();
    expect(screen.getByText("路由 · plugin")).toBeVisible();
    expect(screen.getByText("succeeded · 结果 128 B")).toBeVisible();
    fireEvent.keyDown(document, { key: "Escape" });
    expect(screen.queryByRole("dialog", { name: "团队 Run 检查器" })).toBeNull();
    await waitFor(() => expect(runDetailTrigger).toHaveFocus());
  });

  it("confirms and cancels an active manager Run through the owner-scoped port", async () => {
    const confirm = vi.spyOn(window, "confirm").mockReturnValue(true);
    const team = {
      id: "11111111-1111-4111-8111-111111111111", projectId: "project-1",
      name: "Alpha Agent 团队", goal: "交付 Alpha", defaultAgentId: "agent-1",
      projectManagerAgentId: null, memberCount: 1, createdAtUnixMs: 10, updatedAtUnixMs: 20,
    };
    const detail = {
      team,
      members: [{ agentId: "agent-1", role: "界面设计师", responsibility: "负责产品界面", joinedAtUnixMs: 20 }],
    };
    const activeRun = {
      deliveryId: "delivery-active", messageId: "message-active", agentId: "agent-1",
      lane: "manager" as const, triggerKind: "default_agent" as const,
      deliveryStatus: "running" as const, runStatus: "running" as const,
      turnId: "turn-active", runId: "run-active", responseMessageId: null, lastError: null,
      createdAtUnixMs: 30, updatedAtUnixMs: 40,
    };
    const loadTeamRuns = vi.fn(async () => ({
      teamId: team.id, messageCount: 1, pendingDeliveryCount: 0, runningDeliveryCount: 1,
      completedDeliveryCount: 0, failedDeliveryCount: 0, cancelledDeliveryCount: 0,
      runs: [activeRun],
    }));
    let cancelled = false;
    const cancelTeamRun = vi.fn(async () => { cancelled = true; });
    const port = stubPort({
      listTeams: vi.fn(async () => [team]), loadTeam: vi.fn(async () => detail),
      loadTeamRuns, cancelTeamRun,
    });
    const loadRun = vi.fn(async () => cancelled ? ({
      run: {
        runId: "run-active", taskId: "task-1", status: "cancelled", iteration: 1,
        maxIterations: 32, resultSummary: null, reportContent: null,
        errorMessage: "用户已结束这个未完成的 Agent Run。",
        createdAtUnixMs: 30, updatedAtUnixMs: 50, finishedAtUnixMs: 50,
      },
      events: [], toolCalls: [], eventsHasMore: false, nextOffset: 0,
    }) : ({
        run: {
          runId: "run-active", taskId: "task-1", status: "waiting_tool_result", iteration: 1,
          maxIterations: 32, resultSummary: null, reportContent: null, errorMessage: null,
          createdAtUnixMs: 30, updatedAtUnixMs: 40, finishedAtUnixMs: null,
        },
        events: [], toolCalls: [], eventsHasMore: false, nextOffset: 0,
      }));
    const runInspectorPort: RunInspectorPort = {
      loadGraph: vi.fn(), loadTask: vi.fn(), loadRun,
      retryTask: vi.fn(), cancelTask: vi.fn(), restartTask: vi.fn(), startWithoutTerminal: vi.fn(),
    };
    const runs = (selected: string | null) => <section aria-label="Agent 团队运行">
      <AgentTeamRunsView detail={detail} ownerUserId="owner-1" port={port} profiles={[profile()]}
        runInspectorPort={runInspectorPort} selectedAgentId={selected} onSelectAgent={vi.fn()} />
    </section>;
    render(runs("agent-1"));
    fireEvent.click(await screen.findByRole("button", {
      name: "查看界面设计师的通讯运行详情，运行中，默认 Agent，Run run-active",
    }));
    const closeRunDetail = screen.getByRole("button", { name: "完成" });
    const cancelRun = await screen.findByRole("button", { name: "结束运行" });
    cancelRun.focus();
    fireEvent.keyDown(document, { key: "Tab" });
    expect(closeRunDetail).toHaveFocus();
    closeRunDetail.focus();
    fireEvent.keyDown(document, { key: "Tab", shiftKey: true });
    expect(cancelRun).toHaveFocus();
    fireEvent.click(cancelRun);

    expect(confirm).toHaveBeenCalledWith("结束这个未完成的 Agent Run？已完成的消息和审计记录会保留。");
    await waitFor(() => expect(cancelTeamRun).toHaveBeenCalledWith("owner-1", team.id, "run-active"));
    await waitFor(() => expect(loadRun.mock.calls.length).toBeGreaterThanOrEqual(2));
    await waitFor(() => expect(screen.queryByRole("button", { name: "结束运行" })).toBeNull());
    confirm.mockRestore();
  });

});
