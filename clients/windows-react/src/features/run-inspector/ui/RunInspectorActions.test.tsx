import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { OpenInspectorPhase } from "../application/runInspectorStore";
import { InspectorHeaderActions, InspectorRecoveryActions } from "./RunInspectorActions";

const phase: OpenInspectorPhase = {
  kind: "open",
  lookup: {
    ownerUserId: "user-1",
    conversationId: "conversation-1",
    turnId: "turn-1",
    userMessageId: "message-1",
  },
  graph: {
    has_active_tasks: true,
    root_task_ids: [],
    nodes: [],
    edges: [],
    source_conversation_id: "conversation-1",
    source_turn_id: "turn-1",
    source_user_message_id: "message-1",
  },
  selectedTaskId: "task-1",
  section: "detail",
  taskDetail: {
    task: {
      taskId: "task-1",
      title: "Inspect",
      status: "failed",
      version: 3,
      description: null,
      objective: null,
      resultSummary: null,
      processEntries: [],
      presentationStatus: "failed",
      canRetry: true,
      canCancel: false,
      writeLockBlocker: null,
      canForceRestart: false,
      lastRunId: "run-1",
      modelConfigRef: "model-1",
      thinkingLevel: null,
      createdAtUnixMs: 1,
      updatedAtUnixMs: 2,
    },
    run: null,
  },
  runDetail: null,
  isLoadingTask: false,
  isLoadingSection: false,
  isLoadingOlder: false,
  action: null,
  retryInstruction: "",
  error: null,
};

describe("Run Inspector actions", () => {
  afterEach(cleanup);

  it("collects an optional retry instruction before retrying a failed task", () => {
    const instruction = vi.fn();
    const retry = vi.fn();
    render(
      <InspectorRecoveryActions
        phase={phase}
        onInstruction={instruction}
        onRestart={vi.fn()}
        onRetry={retry}
      />,
    );
    fireEvent.change(screen.getByLabelText("重试说明"), { target: { value: "换一种方式" } });
    fireEvent.click(screen.getByRole("button", { name: "重新运行" }));
    expect(instruction).toHaveBeenCalledWith("换一种方式");
    expect(retry).toHaveBeenCalledOnce();
  });

  it.each([null, "run-1"])("distinguishes dependency blocking from a blocked run (%s)", (lastRunId) => {
    const detail = phase.taskDetail!;
    render(<InspectorRecoveryActions
      phase={{
        ...phase,
        graph: { ...phase.graph, edges: [
          { kind: "prerequisite", source_task_id: "root", target_task_id: "task-1" },
        ] },
        taskDetail: { ...detail, task: { ...detail.task, status: "blocked", canRetry: Boolean(lastRunId), lastRunId } },
      }}
      onInstruction={vi.fn()} onRestart={vi.fn()} onRetry={vi.fn()}
    />);
    expect(Boolean(screen.queryByRole("button", { name: "重新运行" }))).toBe(Boolean(lastRunId));
  });

  it("offers confirmed recovery only for an explicit interruption", () => {
    const restart = vi.fn();
    const detail = phase.taskDetail!;
    const actions = (status: string, errorMessage: string, canForceRestart = false) => (
      <InspectorRecoveryActions
        phase={{ ...phase, taskDetail: {
          task: { ...detail.task, status, canRetry: status !== "cancelled", canForceRestart },
          run: {
            runId: "run-1", taskId: "task-1", status: "failed", iteration: 1, maxIterations: 4,
            resultSummary: null, reportContent: null, errorMessage,
            createdAtUnixMs: 1, updatedAtUnixMs: 2, finishedAtUnixMs: 2,
          },
        } }}
        onInstruction={vi.fn()} onRestart={restart} onRetry={vi.fn()}
      />
    );
    const { rerender } = render(actions("failed", "验收未通过"));
    expect(screen.queryByText("恢复中断的任务")).not.toBeInTheDocument();
    rerender(actions("cancelled", "进程已退出"));
    expect(screen.queryByRole("button")).not.toBeInTheDocument();
    rerender(actions("blocked", "任务执行意外中断，插件进程已退出。", true));
    fireEvent.click(screen.getByRole("button", { name: "恢复中断的任务" }));
    expect(restart).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole("button", { name: "确认恢复" }));
    expect(restart).toHaveBeenCalledOnce();
  });

  it("does not offer stop for a blocked task", () => {
    const detail = phase.taskDetail!;
    render(<InspectorHeaderActions
      phase={{ ...phase, taskDetail: { ...detail, task: { ...detail.task, status: "blocked" } } }}
      onCancel={vi.fn()}
    />);
    expect(screen.queryByRole("button")).not.toBeInTheDocument();
  });

  it("requires explicit confirmation before cancelling an active task", () => {
    const cancel = vi.fn();
    render(
      <InspectorHeaderActions
        phase={{
          ...phase,
          taskDetail: phase.taskDetail
            ? { ...phase.taskDetail, task: { ...phase.taskDetail.task, status: "running", canCancel: true, canRetry: false } }
            : null,
        }}
        onCancel={cancel}
      />,
    );
    fireEvent.click(screen.getByRole("button", { name: "◼ 停止" }));
    expect(cancel).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole("button", { name: "停止" }));
    expect(cancel).toHaveBeenCalledOnce();
  });
});
