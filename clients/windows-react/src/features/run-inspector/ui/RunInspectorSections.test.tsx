import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { OpenInspectorPhase } from "../application/runInspectorStore";
import evidenceFixture from "../../../../../contracts/local-agent/v53/fixtures/task-run-evidence-success.json";
import { taskInspectorDetailSchema } from "../domain/runInspector";
import { TaskCapabilitiesSection, TaskDetailSection, TaskProcessSection } from "./RunInspectorSections";

const phase: OpenInspectorPhase = {
  kind: "open",
  lookup: {
    ownerUserId: "owner-1",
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
      title: "Task",
      status: "reviewing_followup",
      version: 2,
      description: null,
      objective: "Review the follow-up",
      resultSummary: "stale task summary",
      processEntries: [],
      presentationStatus: "reviewing_followup",
      canRetry: false,
      canCancel: true,
      writeLockBlocker: null,
      canForceRestart: false,
      lastRunId: "run-1",
      modelConfigRef: "model-1",
      thinkingLevel: null,
      createdAtUnixMs: 1,
      updatedAtUnixMs: 2,
    },
    run: {
      runId: "run-1",
      taskId: "task-1",
      status: "model_running",
      iteration: 2,
      maxIterations: 8,
      resultSummary: "stale run summary",
      reportContent: "stale model output",
      errorMessage: null,
      createdAtUnixMs: 1,
      updatedAtUnixMs: 2,
      finishedAtUnixMs: null,
    },
  },
  runDetail: null,
  isLoadingTask: false,
  isLoadingSection: false,
  isLoadingOlder: false,
  action: null,
  retryInstruction: "",
  error: null,
};

describe("Run Inspector task detail", () => {
  afterEach(cleanup);

  it("renders Markdown in process entries and task output without exposing raw formatting", () => {
    const taskDetail = { ...phase.taskDetail!, task: { ...phase.taskDetail!.task, status: "succeeded",
      objective: "检查 **项目文件** 和 `sorting.py`", processEntries: [
        { id: "entry", heading: "执行步骤", content: "**已完成**\n\n```python\nprint(1)\n\nprint(2)\n```", createdAtUnixMs: 1 },
      ] } };
    const view = render(<TaskProcessSection phase={{ ...phase, taskDetail }} />);
    expect(screen.getByText("已完成").tagName).toBe("STRONG");
    expect(screen.getByText(/print\(1\)/).closest("pre")).toHaveTextContent("print(1)");
    view.rerender(<TaskDetailSection phase={{ ...phase, taskDetail }} onStartWithoutTerminal={() => {}} />);
    expect(screen.getByText("项目文件").tagName).toBe("STRONG");
    expect(screen.getByText("sorting.py").tagName).toBe("CODE");
  });

  it("renders host acceptance totals, evidence and tools still in progress", () => {
    const { evidence } = evidenceFixture.result;
    const taskDetail = taskInspectorDetailSchema.parse({
      ...phase.taskDetail,
      task: {
        ...phase.taskDetail!.task,
        acceptance: evidence.acceptance,
        capabilityUsage: evidence.capability_usage,
        processEntries: [{ id: "replace", kind: "replace", heading: null, content: "当前进展", createdAtUnixMs: 4000 }],
      },
    });
    const projected = { ...phase, taskDetail };
    const { rerender } = render(<TaskDetailSection phase={projected} onStartWithoutTerminal={() => {}} />);
    expect(screen.getByText("1 / 2 已通过")).toBeVisible();
    expect(screen.getByText("2. 部署服务")).toBeVisible();
    expect(screen.getByText("不适用")).toBeVisible();
    expect(screen.getByText("正在收集日志")).toBeVisible();
    rerender(<TaskCapabilitiesSection phase={projected} />);
    expect(screen.getByText("List Dir")).toBeVisible();
    expect(screen.getByText("running · 1 次")).toBeVisible();
    expect(screen.getByText("Document Create")).toBeVisible();
    rerender(<TaskProcessSection phase={projected} />);
    expect(screen.getByText("当前进展")).toBeVisible();
    expect(screen.queryByRole("time")).toBeNull();
  });

  it("shows the paused lock owner and only offers the permitted action", () => {
    const start = vi.fn();
    const detail = phase.taskDetail!;
    const section = (allowed: boolean) => (
      <TaskDetailSection onStartWithoutTerminal={start} phase={{ ...phase, taskDetail: {
        ...detail,
        task: { ...detail.task, status: "ready", presentationStatus: "waiting_project_lock",
          writeLockBlocker: { task_id: "writer-1", title: "", paused: true, can_start_without_terminal: allowed } },
      } }} />
    );
    const { rerender } = render(section(false));
    expect(screen.getByText("占用任务：writer-1（已暂停）")).toBeVisible();
    expect(screen.queryByRole("button", { name: "无终端运行" })).toBeNull();
    rerender(section(true));
    fireEvent.click(screen.getByRole("button", { name: "无终端运行" }));
    expect(start).toHaveBeenCalledOnce();
  });

  it("shows the detail verdict even when the graph has no matching snapshot", () => {
    const detail = phase.taskDetail!;
    render(<TaskDetailSection onStartWithoutTerminal={() => {}} phase={{ ...phase, taskDetail: {
      ...detail,
      task: { ...detail.task, status: "failed", presentationStatus: "evidence_incomplete" },
    } }} />);
    expect(screen.getByText("部分完成 · 待核验")).toBeInTheDocument();
  });

  it("prioritizes a follow-up gate over stale run output", () => {
    render(<TaskDetailSection onStartWithoutTerminal={() => {}} phase={phase} />);
    expect(screen.getByRole("heading", { name: "审查追加要求" })).toBeInTheDocument();
    expect(screen.getByText("后续执行已暂停，正在审查追加要求。")).toBeInTheDocument();
    expect(screen.queryByText("stale model output")).not.toBeInTheDocument();
    expect(screen.queryByText("stale task summary")).not.toBeInTheDocument();
  });
});
