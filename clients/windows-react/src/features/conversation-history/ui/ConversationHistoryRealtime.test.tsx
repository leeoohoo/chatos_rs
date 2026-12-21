import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import historyFixture from "../../../../../contracts/local-agent/v53/fixtures/conversation-presentation-success.json";
import graphFixture from "../../../../../contracts/local-agent/v53/fixtures/message-task-graph-success.json";
import { conversationHistoryResponseSchema } from "../../../contracts/conversationRunContract";
import type { ConversationRealtimeCursor } from "../../conversation-realtime/domain/conversationRealtime";
import { useRunInspectorStore } from "../../run-inspector/application/runInspectorStore";
import { runInspectorGraphSchema } from "../../run-inspector/domain/runInspector";
import type { RunInspectorPort } from "../../run-inspector/ports/RunInspectorPort";
import { useConversationHistoryStore } from "../application/conversationHistoryStore";
import type { ConversationHistoryPort } from "../ports/ConversationHistoryPort";
import { ConversationHistoryView } from "./ConversationHistoryView";

vi.mock("../../conversation-composer/ui/ConversationComposer", () => ({
  ConversationComposer: () => null,
  AttachmentPreview: () => null,
}));

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  useConversationHistoryStore.getState().reset();
  useRunInspectorStore.getState().reset();
});

it.each([
  { name: "late writeback and task event on the same page", localTurnIds: ["turn-1"] },
  { name: "new task Run with no history revision or known Run ID", localTurnIds: null },
  { name: "reply expecting a local graph", localTurnIds: null, expected: true },
  { name: "legacy Host without page hints", localTurnIds: null, legacy: true },
])("refreshes only the original message for a $name", async ({ localTurnIds, expected, legacy }) => {
  const page = conversationHistoryResponseSchema.parse(historyFixture).result.page;
  // The second fixture reply is a graph writeback. Also cover ordinary text and older Hosts.
  if (!expected) page.visible_replies = page.visible_replies?.filter((reply) => reply.message_id !== "second");
  if (legacy) delete page.task_graph_turn_ids;
  else page.unavailable_turn_ids = ["other-damaged-turn"];
  const initialReads = legacy || expected ? ["message-user-1", "user-2"] : ["message-user-1"];
  const graph = runInspectorGraphSchema.parse({
    ...graphFixture.result.graph,
    has_active_tasks: false,
    nodes: graphFixture.result.graph.nodes.map((node) => ({ ...node, display_status: node.task.display_status })),
  });
  const loadGraph = vi.fn().mockResolvedValue(graph);
  for (const _ of initialReads) loadGraph.mockResolvedValueOnce(null);
  const loadHistory = vi.fn().mockResolvedValueOnce(page).mockResolvedValue({
    ...page, turns: [page.turns[0]], messages: [page.messages[0]], visible_replies: [], attachments: [],
  });
  let notify!: (event: ConversationRealtimeCursor) => void;
  const event = new Promise<ConversationRealtimeCursor>((resolve) => { notify = resolve; });
  const loadPersisted = vi.fn().mockResolvedValue([]);
  renderHistory(loadHistory, event, loadGraph, loadPersisted);

  await waitFor(() => expect(loadGraph).toHaveBeenCalledTimes(initialReads.length));
  expect(screen.queryByRole("button", { name: /运行详情/ })).toBeNull();
  expect(screen.getByText("正文")).toBeVisible();
  if (!legacy) expect(screen.getByText("有 1 轮对话未能完整加载。")).toBeVisible();
  expect(screen.queryByText("旧结果")).toBeNull();
  expect(loadPersisted).toHaveBeenCalledTimes(1);
  await act(async () => {
    notify({
      nextCursor: 1, affected: true, conversationVersion: 7, localTurnIds,
      runIds: ["new-task-run"], taskTurnIds: ["turn-1"],
    });
  });
  expect(await screen.findByRole("button", { name: /运行详情/ })).toBeVisible();
  expect(loadGraph.mock.calls.map(([lookup]) => lookup.userMessageId)).toEqual([
    ...initialReads, "message-user-1",
  ]);
  if (localTurnIds) {
    expect(loadHistory).toHaveBeenLastCalledWith("user-1", "conversation-1", undefined, ["turn-1"]);
  } else {
    expect(loadHistory).toHaveBeenCalledOnce();
  }
  expect(screen.getByText("别发布")).toBeVisible();
});

function renderHistory(
  loadHistory: ConversationHistoryPort["loadHistory"], event: Promise<ConversationRealtimeCursor>,
  loadGraph = vi.fn(), loadPersisted = vi.fn().mockResolvedValue([]),
  loadTask: RunInspectorPort["loadTask"] = vi.fn(),
) {
  render(
    <ConversationHistoryView
      ownerUserId="user-1" conversationId="conversation-1" assistantName="助理"
      port={{ loadHistory }}
      composerPort={{ sendDraft: vi.fn() }}
      realtimePort={{ poll: vi.fn().mockReturnValueOnce(event).mockResolvedValue({
        nextCursor: 1, affected: false, conversationVersion: 7,
      }) }}
      runInspectorPort={{
        loadGraph, loadTask, loadRun: vi.fn(), retryTask: vi.fn(), cancelTask: vi.fn(),
        restartTask: vi.fn(), startWithoutTerminal: vi.fn(),
      }}
      askUserPort={{ loadPrompts: async () => [], submitPrompt: vi.fn(), cancelPrompt: vi.fn() }}
      runtimeSettingsPort={{
        load: vi.fn(), selectModel: vi.fn(), selectReasoningLevel: vi.fn(), selectRemoteConnection: vi.fn(),
      }}
      attachmentPort={{
        activateScope: vi.fn(), deactivateScope: vi.fn(), pickFiles: vi.fn(), importClipboard: vi.fn(),
        discard: vi.fn(), previewText: vi.fn(), loadPersisted, previewPersistedText: vi.fn(),
        onStaged: vi.fn(), onDragState: vi.fn(),
      }}
    />,
  );
}

it("shows inline task controls only for native-mapped replies and opens that reply's task", async () => {
  const page = conversationHistoryResponseSchema.parse(historyFixture).result.page;
  page.reply_task_references = [
    { display_id: "callback", task_id: "task-1", conversation_id: "conversation-1", turn_id: "turn-1", user_message_id: "message-user-1" },
    { display_id: "legacy::task-B", task_id: "task-B", conversation_id: "conversation-1", turn_id: "turn-1", user_message_id: "message-user-1" },
  ];
  const graph = runInspectorGraphSchema.parse({ ...graphFixture.result.graph, has_active_tasks: false,
    nodes: graphFixture.result.graph.nodes.map((node) => ({ ...node, display_status: node.task.display_status })) });
  const loadTask = vi.fn().mockImplementation(async (_lookup, taskId) => ({ graph, selectedTaskId: taskId,
    detail: null, error: "测试记录没有附加详情" }));
  renderHistory(vi.fn().mockResolvedValue(page), new Promise(() => {}), vi.fn().mockResolvedValue(graph),
    vi.fn().mockResolvedValue([]), loadTask);
  await waitFor(() => expect(screen.getAllByRole("button", { name: "执行过程" })).toHaveLength(2));
  const controls = screen.getAllByRole("button", { name: "执行过程" });
  await waitFor(() => expect(controls[1]).toBeEnabled());
  fireEvent.click(controls[1]);
  await waitFor(() => expect(loadTask).toHaveBeenCalledExactlyOnceWith({ ownerUserId: "user-1",
    conversationId: "conversation-1", turnId: "turn-1", userMessageId: "message-user-1" }, "task-B"));
  expect(screen.queryByRole("dialog")).toBeNull();
  expect(screen.getAllByRole("button", { name: "任务详情" })).toHaveLength(2);
});

it("shows a local preview only on request and recovers when online", async () => {
  const page = conversationHistoryResponseSchema.parse(historyFixture).result.page;
  const loadHistory = vi.fn().mockRejectedValueOnce(new Error("offline"))
    .mockResolvedValueOnce(page).mockResolvedValue({ ...page, pending_turn_ids: [] });
  renderHistory(loadHistory, new Promise(() => {}), vi.fn().mockResolvedValue(null));
  fireEvent.click(await screen.findByRole("button", { name: "查看本地记录" }));
  expect(await screen.findByText("仅显示本机最近记录")).toBeVisible();
  expect(screen.getByText("有 1 轮待同步")).toBeVisible();
  expect(screen.queryByText("加载更早消息")).toBeNull();
  expect(loadHistory).toHaveBeenLastCalledWith("user-1", "conversation-1", undefined, []);
  await act(async () => { window.dispatchEvent(new Event("online")); });
  expect(await screen.findByText("加载更早消息")).toBeVisible();
  expect(screen.queryByText("仅显示本机最近记录")).toBeNull();
  expect(screen.queryByText("有 1 轮待同步")).toBeNull();
  expect(screen.getAllByText("正文")).toHaveLength(1);
  expect(loadHistory).toHaveBeenCalledTimes(3);
});

it("bounds retries, labels an empty preview and removes recovery handlers on unmount", async () => {
  const page = conversationHistoryResponseSchema.parse(historyFixture).result.page;
  const loadHistory = vi.fn().mockRejectedValueOnce(new Error("offline"))
    .mockResolvedValueOnce({ ...page, turns: [], messages: [], attachments: [], visible_replies: [] })
    .mockRejectedValue(new Error("offline"));
  renderHistory(loadHistory, new Promise(() => {}));
  const preview = await screen.findByRole("button", { name: "查看本地记录" });
  vi.useFakeTimers();
  await act(async () => { fireEvent.click(preview); });
  expect(screen.getByText("本机暂无历史记录，重连后可查看云端记录。")).toBeVisible();
  expect(screen.queryByText("有 1 轮待同步")).toBeNull();
  await act(async () => { await vi.advanceTimersByTimeAsync(1999); });
  expect(loadHistory).toHaveBeenCalledTimes(2);
  await act(async () => { await vi.advanceTimersByTimeAsync(60_000); });
  expect(loadHistory).toHaveBeenCalledTimes(6);
  expect(screen.getByRole("button", { name: "重新同步" })).toBeEnabled();
  cleanup();
  window.dispatchEvent(new Event("online"));
  expect(loadHistory).toHaveBeenCalledTimes(6);
});
