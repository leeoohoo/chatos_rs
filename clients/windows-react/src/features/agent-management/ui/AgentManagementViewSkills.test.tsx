import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { useAgentManagementStore } from "../application/agentManagementStore";
import { useAgentSkillManagementStore } from "../application/agentSkillManagementStore";
import { useAgentTeamConversationStore } from "../application/agentTeamConversationStore";
import { useAgentTeamRunStore } from "../application/agentTeamRunStore";
import { useAgentTeamStore } from "../application/agentTeamStore";
import { useAgentTeamTodoStore } from "../application/agentTeamTodoStore";
import { type AgentProfileActivitySnapshot } from "../domain/agentManagement";
import { AgentManagementView } from "./AgentManagementView";

import {
  renderView,
  activityItem,
  deferred,
  skillProjection,
  stubPort,
  profile,
} from "./AgentManagementViewFixtures";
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

  it("does not let a late profile response overwrite the newly selected Agent", async () => {
    const first = deferred<AgentProfileActivitySnapshot>();
    const second = deferred<AgentProfileActivitySnapshot>();
    const secondProfile = { ...profile(), id: "agent-2", name: "后端工程师" };
    const loadProfileActivity = vi.fn((_owner: string, agentId: string) => (
      agentId === "agent-1" ? first.promise : second.promise
    ));
    const port = stubPort({
      listProfiles: vi.fn(async () => [profile(), secondProfile]),
      loadProfileActivity,
    });
    renderView(port);
    await screen.findByText("后端工程师");

    const firstCard = screen.getByText("界面设计师").closest("article")!;
    const secondCard = screen.getByText("后端工程师").closest("article")!;
    fireEvent.click(firstCard);
    await waitFor(() => expect(loadProfileActivity).toHaveBeenCalledWith("owner-1", "agent-1"));
    fireEvent.click(secondCard);
    await waitFor(() => expect(loadProfileActivity).toHaveBeenCalledWith("owner-1", "agent-2"));
    second.resolve({
      agentId: "agent-2",
      hasActiveDelivery: false,
      items: [activityItem("agent-2", "run-second", "completed")],
    });
    expect(await screen.findByText(/Run run-second/)).toBeVisible();

    first.resolve({
      agentId: "agent-1",
      hasActiveDelivery: false,
      items: [activityItem("agent-1", "run-first", "completed")],
    });
    await first.promise;
    await waitFor(() => {
      expect(screen.getByRole("region", { name: "后端工程师 运行动态" })).toBeVisible();
      expect(screen.queryByText(/Run run-first/)).not.toBeInTheDocument();
    });
  });

  it("opens the native prepared conversation when all Agent chat dependencies are available", async () => {
    const roomId = "11111111-1111-4111-8111-111111111111";
    const prepareConversation = vi.fn(async () => ({
      roomId,
      agentId: "agent-1",
      conversationId: `agent-direct-v2-${roomId}`,
      title: "界面设计师",
      createdAtUnixMs: 10,
      updatedAtUnixMs: 20,
    }));
    const port = stubPort({
      prepareConversation,
      sendConversationDraft: vi.fn(),
      loadConversationActivity: vi.fn(async () => ({
        roomId,
        agentId: "agent-1",
        conversationId: `agent-direct-v2-${roomId}`,
        conversationVersion: 2,
        hasActiveDelivery: false,
        items: [{
          deliveryId: "delivery-1",
          roomId,
          agentId: "agent-1",
          turnId: "turn-1",
          runId: "run-1",
          deliveryStatus: "completed" as const,
          runStatus: "succeeded" as const,
          responseMessageId: "answer-1",
          createdAtUnixMs: 10,
          updatedAtUnixMs: 20,
        }],
      })),
    });
    render(
      <AgentManagementView
        askUserPort={{} as never}
        attachmentPort={{} as never}
        historyPort={{} as never}
        ownerUserId="owner-1"
        port={port}
        realtimePort={{} as never}
        runInspectorPort={{} as never}
        runtimeSettingsPort={{} as never}
      />,
    );
    await screen.findByText("界面设计师");

    const directButton = screen.getByRole("button", { name: "私聊" });
    expect(directButton).toBeEnabled();
    fireEvent.click(directButton);

    await waitFor(() => expect(prepareConversation).toHaveBeenCalledWith("owner-1", "agent-1"));
    expect(await screen.findByLabelText("界面设计师 Agent 私聊")).toBeVisible();
    expect(screen.getByTestId("agent-conversation-history")).toHaveAttribute("data-agent-bound", "true");
    expect(screen.getByTestId("agent-conversation-history")).toHaveAttribute("data-assistant-name", "界面设计师");
    expect(screen.getByRole("button", { name: "返回 Agent 管理" })).toBeEnabled();
    expect(await screen.findByText("最近 1 次运行")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "查看动态" }));
    expect(screen.getByText("Run 已完成")).toBeVisible();
    expect(screen.getByText(/Delivery delivery-1/)).toBeVisible();
  });

  it("shows complete staffing facts and sends the Human approval decision", async () => {
    const roomId = "11111111-1111-4111-8111-111111111111";
    const proposal = {
      id: "proposal-1",
      kind: "agentCreation" as const,
      sourceRoomId: roomId,
      proposerAgentId: "agent-1",
      status: "pending" as const,
      name: "后端工程师",
      role: "服务端负责人",
      responsibility: "负责服务端交付",
      rolePrompt: "严格参考现有架构完成服务端任务",
      thinkingLevel: "high" as const,
      professionKey: "backend_engineer" as const,
      rationale: "团队存在长期后端职责缺口",
      targetTeamId: null,
      targetAgentId: null,
      reason: null,
      handoffPlan: null,
      createdAtUnixMs: 30,
    };
    const resolveStaffingProposal = vi.fn(async () => ({
      proposalId: proposal.id,
      kind: proposal.kind,
      status: "approved" as const,
      sourceRoomId: roomId,
      affectedTeamId: null,
      createdAgentId: "agent-created",
    }));
    const port = stubPort({
      prepareConversation: vi.fn(async () => ({
        roomId, agentId: "agent-1", conversationId: `agent-direct-v2-${roomId}`,
        title: "界面设计师", createdAtUnixMs: 10, updatedAtUnixMs: 20,
      })),
      loadConversationActivity: vi.fn(async () => ({
        roomId, agentId: "agent-1", conversationId: `agent-direct-v2-${roomId}`,
        conversationVersion: 1, hasActiveDelivery: false, items: [],
      })),
      listStaffingProposals: vi.fn(async () => [proposal]),
      resolveStaffingProposal,
      sendConversationDraft: vi.fn(),
    });
    render(
      <AgentManagementView
        askUserPort={{} as never}
        attachmentPort={{} as never}
        historyPort={{} as never}
        ownerUserId="owner-1"
        port={port}
        realtimePort={{} as never}
        runInspectorPort={{} as never}
        runtimeSettingsPort={{} as never}
      />,
    );
    await screen.findByText("界面设计师");
    fireEvent.click(screen.getByRole("button", { name: "私聊" }));
    expect(await screen.findByRole("region", { name: "待审批人员提案" })).toBeVisible();
    expect(await screen.findByText("创建 Agent：后端工程师")).toBeVisible();
    expect(screen.getByText("负责服务端交付")).toBeVisible();
    expect(screen.getByText("团队存在长期后端职责缺口")).toBeVisible();
    fireEvent.click(screen.getByText("查看完整角色提示词"));
    expect(screen.getByText("严格参考现有架构完成服务端任务")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "批准" }));
    await waitFor(() => expect(resolveStaffingProposal).toHaveBeenCalledWith(
      "owner-1", roomId, proposal.id, proposal.kind, true,
    ));
    await waitFor(() => expect(screen.queryByRole("region", { name: "待审批人员提案" })).not.toBeInTheDocument());
  });

  it("edits the macOS-compatible bilingual Skill catalog", async () => {
    const item = {
      kind: "profession" as const,
      key: "project_manager",
      label: "项目经理",
      labelEn: "Project Manager",
      description: "推进项目",
      descriptionEn: "Deliver projects",
      categoryKey: "management",
      categoryLabel: "管理与领导",
      categoryLabelEn: "Management & Leadership",
      markdown: "# 项目经理",
      markdownEn: "# Project Manager",
      customized: false,
      ...skillProjection("profession", "project_manager"),
    };
    const port = stubPort({
      loadSkillCatalog: vi.fn(async () => [item]),
      saveSkillOverride: vi.fn(async (_owner, input) => ({ ...item, ...input, customized: true })),
      resetSkillOverride: vi.fn(async () => item),
    });
    const onContextLanguageChange = vi.fn();
    render(
      <AgentManagementView
        contextLanguage="zh-CN"
        onContextLanguageChange={onContextLanguageChange}
        ownerUserId="owner-1"
        port={port}
      />,
    );
    await screen.findByText("界面设计师");
    fireEvent.click(screen.getByRole("button", { name: "Skill 管理" }));
    expect(await screen.findByRole("dialog", { name: "Skill 管理" })).toBeVisible();
    expect(screen.getByLabelText("名称")).toHaveValue("项目经理");
    fireEvent.click(screen.getByRole("button", { name: "参考资料" }));
    expect(screen.getByRole("listbox", { name: "Skill 参考资料" })).toBeVisible();
    expect(screen.getByText("4 bytes")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "English" }));
    expect(onContextLanguageChange).toHaveBeenCalledWith("en-US");
    fireEvent.change(screen.getByLabelText("名称"), { target: { value: "Delivery Lead" } });
    fireEvent.click(screen.getByRole("button", { name: "保存" }));
    await waitFor(() => expect(port.saveSkillOverride).toHaveBeenCalledWith("owner-1", expect.objectContaining({
      key: "project_manager",
      label: "项目经理",
      labelEn: "Delivery Lead",
      markdown: "# 项目经理",
      markdownEn: "# Project Manager",
    })));
  });
});
