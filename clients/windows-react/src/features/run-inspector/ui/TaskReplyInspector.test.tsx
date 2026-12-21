import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type { RunInspectorGraph, TaskInspectorDetail } from "../domain/runInspector";
import type { RunInspectorPort } from "../ports/RunInspectorPort";
import { useRunInspectorStore } from "../application/runInspectorStore";
import { RunInspectorSheet } from "./RunInspector";
import { TaskReplyInspector } from "./TaskReplyInspector";

const lookup = { ownerUserId: "owner", conversationId: "conversation", turnId: "turn", userMessageId: "user" };
const graph: RunInspectorGraph = {
  has_active_tasks: false, preferred_task_id: "task-1", root_task_ids: ["task-1", "task-2"],
  nodes: ["task-1", "task-2"].map((id) => ({
    task: { graph_id: "graph", owner_user_id: "owner", source_entity_type: "conversation_turn", source_entity_id: "turn",
      task_id: id, title: id, model_config_ref: "model", model_config_revision: "1", input: {}, status: "succeeded",
      active_run_id: null, version: 1, created_at_unix_ms: 1, updated_at_unix_ms: 2 },
    display_status: "succeeded", depth: 0, is_root: true, is_current_message: true,
  })),
  edges: [], source_conversation_id: "conversation", source_turn_id: "turn", source_user_message_id: "user",
};

function detail(id: string, content = `过程 ${id}`): TaskInspectorDetail {
  return { task: { taskId: id, title: `任务 ${id}`, status: "succeeded", presentationStatus: "succeeded",
    version: 1, description: null, objective: `目标 ${id}`, resultSummary: `结果 ${id}`,
    processEntries: [{ id: `${id}-entry`, heading: "执行记录", content, createdAtUnixMs: 1 }],
    writeLockBlocker: null, canRetry: false, canCancel: false, canForceRestart: false,
    lastRunId: null, modelConfigRef: "model", thinkingLevel: null, createdAtUnixMs: 1, updatedAtUnixMs: 2 }, run: null };
}

function port(): RunInspectorPort {
  return { loadGraph: vi.fn().mockResolvedValue(graph),
    loadTask: vi.fn().mockImplementation(async (_lookup, id) => ({ graph, selectedTaskId: id, detail: detail(id), error: null })),
    loadRun: vi.fn(), retryTask: vi.fn(), cancelTask: vi.fn(), restartTask: vi.fn(), startWithoutTerminal: vi.fn() };
}

beforeEach(() => useRunInspectorStore.getState().reset("owner"));
afterEach(() => { cleanup(); vi.useRealTimers(); });

it("expands each reply's own process and details inline, switches sections and collapses on a second click", async () => {
  const inspector = port();
  render(<>
    <article aria-label="回复一"><TaskReplyInspector lookup={lookup} taskId="task-1" replyId="reply-1" port={inspector} /></article>
    <article aria-label="回复二"><TaskReplyInspector lookup={lookup} taskId="task-2" replyId="reply-2" port={inspector} /></article>
    <RunInspectorSheet port={inspector} />
  </>);
  const second = within(screen.getByRole("article", { name: "回复二" }));
  await waitFor(() => expect(second.getByRole("button", { name: "执行过程" })).toBeEnabled());
  fireEvent.click(second.getByRole("button", { name: "执行过程" }));
  expect(await screen.findByText("过程 task-2")).toBeVisible();
  expect(inspector.loadTask).toHaveBeenCalledExactlyOnceWith(lookup, "task-2");
  expect(screen.queryByRole("dialog")).toBeNull();
  expect(second.getByRole("button", { name: "执行过程" })).toHaveAttribute("aria-expanded", "true");
  fireEvent.click(second.getByRole("button", { name: "任务详情" }));
  expect(await screen.findByText("目标 task-2")).toBeVisible();
  expect(screen.queryByText("过程 task-2")).toBeNull();
  expect(inspector.loadTask).toHaveBeenCalledTimes(1);
  fireEvent.click(within(screen.getByRole("article", { name: "回复一" })).getByRole("button", { name: "执行过程" }));
  expect(await screen.findByText("过程 task-1")).toBeVisible();
  expect(screen.queryByText("目标 task-2")).toBeNull();
  const process = within(screen.getByRole("article", { name: "回复一" })).getByRole("button", { name: "执行过程" });
  fireEvent.click(process);
  expect(screen.queryByText("过程 task-1")).toBeNull();
  expect(process).toHaveAttribute("aria-expanded", "false");
});

it("keeps the reply's task and section when opening the full workspace and restores inline focus on collapse", async () => {
  const inspector = port();
  render(<><TaskReplyInspector lookup={lookup} taskId="task-2" replyId="reply-2" port={inspector} /><RunInspectorSheet port={inspector} /></>);
  const trigger = screen.getByRole("button", { name: "执行过程" });
  await waitFor(() => expect(trigger).toBeEnabled());
  fireEvent.click(trigger);
  await screen.findByText("过程 task-2");
  fireEvent.keyDown(screen.getByRole("region", { name: "执行过程" }), { key: "Escape" });
  expect(trigger).toHaveFocus();
  expect(screen.queryByRole("region", { name: "执行过程" })).toBeNull();
  await waitFor(() => expect(trigger).toBeEnabled());
  fireEvent.click(trigger);
  await screen.findByText("过程 task-2");
  fireEvent.click(screen.getByRole("button", { name: "完整任务工作区" }));
  const dialog = await screen.findByRole("dialog", { name: "任务工作区" });
  expect(within(dialog).getByRole("tab", { name: "执行过程" })).toHaveAttribute("aria-selected", "true");
  expect(await within(dialog).findByText("过程 task-2")).toBeVisible();
  expect(screen.queryByRole("region", { name: "执行过程" })).toBeNull();
});

it("refreshes live process entries and ignores a late response after switching replies", async () => {
  const inspector = port();
  let finish!: (value: unknown) => void;
  const pending = new Promise(resolve => { finish = resolve; });
  vi.mocked(inspector.loadTask).mockReturnValueOnce(pending as ReturnType<RunInspectorPort["loadTask"]>);
  render(<>
    <article aria-label="一"><TaskReplyInspector lookup={lookup} taskId="task-1" replyId="one" port={inspector} /></article>
    <article aria-label="二"><TaskReplyInspector lookup={lookup} taskId="task-2" replyId="two" port={inspector} /></article>
  </>);
  await waitFor(() => expect(within(screen.getByRole("article", { name: "一" })).getByRole("button", { name: "执行过程" })).toBeEnabled());
  fireEvent.click(within(screen.getByRole("article", { name: "一" })).getByRole("button", { name: "执行过程" }));
  await waitFor(() => expect(inspector.loadTask).toHaveBeenCalledTimes(1));
  fireEvent.click(within(screen.getByRole("article", { name: "二" })).getByRole("button", { name: "执行过程" }));
  await screen.findByText("过程 task-2");
  await act(async () => { finish({ graph, selectedTaskId: "task-1", detail: detail("task-1", "迟到结果"), error: null }); });
  expect(screen.queryByText("迟到结果")).toBeNull();
  vi.mocked(inspector.loadTask).mockResolvedValue({ graph, selectedTaskId: "task-2", detail: detail("task-2", "最新工具执行记录"), error: null });
  await act(async () => useRunInspectorStore.getState().invalidateRuns("owner", "conversation", {
    runIds: [], taskTurnIds: ["turn"], refreshedTurnIds: [], reconcile: false,
  }));
  expect(await screen.findByText("最新工具执行记录")).toBeVisible();
});

it("offers retry after a task read fails and never opens an unmounted reply after a slow probe", async () => {
  const inspector = port();
  vi.mocked(inspector.loadTask).mockRejectedValueOnce(new Error("读取失败"));
  render(<TaskReplyInspector lookup={lookup} taskId="task-2" replyId="reply" port={inspector} />);
  await waitFor(() => expect(screen.getByRole("button", { name: "执行过程" })).toBeEnabled());
  fireEvent.click(screen.getByRole("button", { name: "执行过程" }));
  expect(await screen.findByText("读取失败")).toBeVisible();
  fireEvent.click(screen.getByRole("button", { name: "重新加载" }));
  expect(await screen.findByText("过程 task-2")).toBeVisible();
  cleanup();
  expect(useRunInspectorStore.getState().phase.kind).toBe("closed");
  useRunInspectorStore.getState().reset("owner");
  let finish!: (value: RunInspectorGraph) => void;
  vi.mocked(inspector.loadGraph).mockReturnValue(new Promise(resolve => { finish = resolve; }));
  const view = render(<TaskReplyInspector lookup={lookup} taskId="task-1" replyId="gone" port={inspector} />);
  fireEvent.click(screen.getByRole("button", { name: "执行过程" }));
  view.unmount();
  await act(async () => finish(graph));
  expect(useRunInspectorStore.getState().phase.kind).toBe("closed");
});
