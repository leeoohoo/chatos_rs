import { inspectorKey } from "./graphRefresh";
import { beforeEach, describe, expect, it, vi } from "vitest";
import type {
  RunInspectorDetail,
  RunInspectorGraph,
  TaskInspectorDetail,
  TaskInspectorSnapshot,
} from "../domain/runInspector";
import type { RunInspectorPort } from "../ports/RunInspectorPort";
import { useRunInspectorStore } from "./runInspectorStore";
import { taskInspectorSnapshotSchema } from "../domain/runInspector";

const lookup = {
  ownerUserId: "user-1",
  conversationId: "conversation-1",
  turnId: "turn-1",
  userMessageId: "message-user-1",
};

const graph: RunInspectorGraph = {
  has_active_tasks: true,
  root_task_ids: ["task-1"],
  nodes: [{
    task: {
      graph_id: "graph-1",
      owner_user_id: "user-1",
      source_entity_type: "conversation_turn",
      source_entity_id: "turn-1",
      task_id: "task-1",
      title: "Inspect",
      model_config_ref: "model-1",
      model_config_revision: "revision-1",
      input: {},
      status: "running",
      active_run_id: "run-1",
      version: 1,
      created_at_unix_ms: 1,
      updated_at_unix_ms: 1,
    },
    display_status: "running",
    depth: 0,
    is_root: true,
    is_current_message: true,
  }],
  edges: [],
  source_conversation_id: "conversation-1",
  source_turn_id: "turn-1",
  source_user_message_id: "message-user-1",
};

const taskDetail: TaskInspectorDetail = {
  task: {
    taskId: "task-1",
    title: "Inspect",
    status: "running",
    version: 1,
    description: "description",
    objective: "objective",
    resultSummary: null,
    processEntries: [],
    presentationStatus: "running",
    canRetry: false,
    canCancel: true,
    writeLockBlocker: null,
    canForceRestart: false,
    lastRunId: "run-1",
    modelConfigRef: "model-1",
    thinkingLevel: "medium",
    createdAtUnixMs: 1,
    updatedAtUnixMs: 2,
  },
  run: null,
};

const latest: RunInspectorDetail = {
  run: {
    runId: "run-1",
    taskId: "task-1",
    status: "model_running",
    iteration: 2,
    maxIterations: 8,
    resultSummary: null,
    reportContent: null,
    errorMessage: null,
    createdAtUnixMs: 100,
    updatedAtUnixMs: 103,
    finishedAtUnixMs: null,
  },
  events: [
    { cursor: 103, eventId: "event-103", eventType: "tool.completed", summary: "done", status: "completed", createdAtUnixMs: 103 },
    { cursor: 102, eventId: "event-102", eventType: "tool.started", summary: null, status: "running", createdAtUnixMs: 102 },
  ],
  eventsHasMore: true,
  nextOffset: 2,
};

function snapshot(detail: TaskInspectorDetail = taskDetail, source = graph): TaskInspectorSnapshot {
  const { task } = detail;
  return {
    graph: { ...source, nodes: source.nodes.map((node) => ({
      ...node, task: { ...node.task, task_id: task.taskId, version: task.version, active_run_id: task.lastRunId },
    })) },
    selectedTaskId: task.taskId, detail, error: null,
  };
}

describe("run inspector store", () => {
  beforeEach(() => useRunInspectorStore.getState().reset("user-1"));

  it("opens the reply's task and requested section instead of the graph's preferred task", async () => {
    const detail = { ...taskDetail, task: { ...taskDetail.task, taskId: "reply-task" } };
    const loadTask = vi.fn().mockResolvedValue(snapshot(detail));
    const port = stubPort({ loadTask });
    await useRunInspectorStore.getState().probe(port, lookup);
    await useRunInspectorStore.getState().open(port, lookup, {
      taskId: "reply-task", section: "process", inlineReplyId: "reply-1",
    });
    expect(loadTask).toHaveBeenCalledExactlyOnceWith(lookup, "reply-task");
    expect(openPhase()).toMatchObject({ selectedTaskId: "reply-task", section: "process", inlineReplyId: "reply-1" });
  });

  it("never displays another task's result under a reply whose task disappeared", async () => {
    const port = stubPort({ loadTask: vi.fn().mockResolvedValue(snapshot()) });
    await useRunInspectorStore.getState().probe(port, lookup);
    await useRunInspectorStore.getState().open(port, lookup, {
      taskId: "removed-task", section: "detail", inlineReplyId: "reply-1",
    });
    expect(openPhase().taskDetail).toBeNull();
    expect(openPhase().selectedTaskId).toBe("removed-task");
    expect(openPhase().error).toContain("当前回复对应的任务已不可用");
  });

  it("reads one native snapshot per refresh and replaces a missing selection in both views", async () => {
    const loadGraph = vi.fn().mockResolvedValue(graph);
    const replacement = snapshot({ ...taskDetail, task: { ...taskDetail.task, taskId: "task-2", lastRunId: "run-2" } });
    const loadTask = vi.fn().mockResolvedValueOnce(snapshot()).mockResolvedValueOnce(replacement);
    const port = stubPort({ loadGraph, loadTask });
    await open(port);
    const store = useRunInspectorStore.getState();
    store.setRetryInstruction("for task 1");
    await store.refresh(port);
    expect(loadGraph).toHaveBeenCalledOnce();
    expect(loadTask).toHaveBeenCalledTimes(2);
    expect(openPhase().selectedTaskId).toBe("task-2");
    expect(openPhase().taskDetail?.task.lastRunId).toBe("run-2");
    expect(openPhase().retryInstruction).toBe("");
    expect(useRunInspectorStore.getState().probes[inspectorKey(lookup)].phase).toEqual({
      kind: "available", graph: replacement.graph,
    });
  });

  it("rejects mismatched node, version or Run identities in the native snapshot", () => {
    const value = snapshot();
    expect(taskInspectorSnapshotSchema.safeParse(value).success).toBe(true);
    for (const change of [{ taskId: "other" }, { version: 2 }, { lastRunId: "old" }]) {
      expect(taskInspectorSnapshotSchema.safeParse({
        ...value, detail: { ...taskDetail, task: { ...taskDetail.task, ...change } },
      }).success).toBe(false);
    }
  });

  it("loads task details before the selected section", async () => {
    const calls: string[] = [];
    const port = stubPort({
      loadTask: async () => {
        calls.push("task");
        return snapshot();
      },
      loadRun: async () => {
        calls.push("run");
        return latest;
      },
    });
    await open(port);
    expect(calls).toEqual(["task"]);
    await useRunInspectorStore.getState().setSection(port, "run");
    expect(calls).toEqual(["task", "run"]);
    expect(openPhase().runDetail?.events[0]?.eventId).toBe("event-103");
  });

  it("merges older events by durable event identity", async () => {
    const older = {
      ...latest,
      events: [
        latest.events[1]!,
        { cursor: 101, eventId: "event-101", eventType: "model.updated", summary: null, status: "model_running", createdAtUnixMs: 101 },
      ],
      eventsHasMore: false,
      nextOffset: 4,
    };
    const port = stubPort({
      loadRun: async (_owner, _run, offset) => offset === 0 ? latest : older,
    });
    await open(port);
    await useRunInspectorStore.getState().setSection(port, "run");
    await useRunInspectorStore.getState().loadOlder(port);
    expect(openPhase().runDetail?.events.map((event) => event.eventId)).toEqual([
      "event-103", "event-102", "event-101",
    ]);
  });

  it("keeps the expanded pane visible during polling and clears it for a replacement run", async () => {
    const older = { ...latest, events: [{ ...latest.events[1]!, eventId: "event-101", cursor: 101 }],
      eventsHasMore: false, nextOffset: 3 };
    const expanded = { ...older, events: [...latest.events, ...older.events] };
    const loadRun = vi.fn().mockResolvedValueOnce(latest).mockResolvedValueOnce(older)
      .mockResolvedValueOnce(expanded).mockRejectedValueOnce(new Error("Run loading"));
    let resolveTask!: (value: TaskInspectorDetail) => void;
    const pending = new Promise<TaskInspectorDetail>((resolve) => { resolveTask = resolve; });
    const loadTask = vi.fn().mockResolvedValueOnce(taskDetail).mockReturnValueOnce(pending)
      .mockResolvedValueOnce({ ...taskDetail, task: { ...taskDetail.task, lastRunId: "run-2" } });
    const port = stubPort({ loadRun, loadTask: async () => snapshot(await loadTask()) });
    await open(port);
    const store = useRunInspectorStore.getState();
    await store.setSection(port, "run");
    await store.loadOlder(port);
    const refreshing = store.refresh(port);
    await Promise.resolve();
    expect(openPhase().runDetail?.events).toHaveLength(3);
    expect(openPhase().isLoadingTask).toBe(false);
    resolveTask(taskDetail);
    await refreshing;
    expect(loadRun).toHaveBeenLastCalledWith("user-1", "run-1", 0, 3);
    expect(openPhase().runDetail?.events).toHaveLength(3);
    await store.refresh(port);
    expect(loadRun).toHaveBeenLastCalledWith("user-1", "run-2", 0, undefined);
    expect(openPhase().runDetail).toBeNull();
  });

  it("drops superseded evidence before a replacement Run detail finishes", async () => {
    const replacement = { ...graph, nodes: graph.nodes.map((node) => ({
      ...node, task: { ...node.task, active_run_id: "run-2" },
    })) };
    const port = stubPort({
      loadTask: vi.fn().mockResolvedValueOnce(snapshot()).mockResolvedValueOnce({
        graph: replacement, selectedTaskId: "task-1", detail: null, error: "offline",
      }),
    });
    await open(port);
    const store = useRunInspectorStore.getState();
    await store.setSection(port, "run");
    expect(openPhase().runDetail?.run.runId).toBe("run-1");
    await store.refresh(port);
    expect(openPhase().graph).toBe(replacement);
    expect(openPhase().error).toBe("offline");
    expect(openPhase().taskDetail).toBeNull();
    expect(openPhase().runDetail).toBeNull();
  });

  it("hands an unread event back to the launcher if the sheet closes mid-refresh", async () => {
    let finish!: (value: RunInspectorGraph) => void;
    const pending = new Promise<RunInspectorGraph>((resolve) => { finish = resolve; });
    const port = stubPort({ loadTask: vi.fn().mockResolvedValueOnce(snapshot())
      .mockImplementationOnce(async () => snapshot(taskDetail, await pending)) });
    await open(port);
    const store = useRunInspectorStore.getState();
    store.invalidateRuns(lookup.ownerUserId, lookup.conversationId,
      { runIds: ["run-1"], refreshedTurnIds: [], reconcile: false });
    const reading = store.refresh(port);
    store.close();
    finish(graph);
    await reading;
    expect(useRunInspectorStore.getState().probes[inspectorKey(lookup)].pending).toBe("refresh");
  });

  it("preserves a stable graph across a transient empty refresh", async () => {
    const port = stubPort({ loadTask: vi.fn().mockResolvedValueOnce(snapshot()).mockResolvedValueOnce(null) });
    await open(port);
    await useRunInspectorStore.getState().refresh(port);
    const stable = openPhase().graph;
    expect("nodes" in stable && stable.nodes).toHaveLength(1);
    expect(openPhase().selectedTaskId).toBe("task-1");
  });

  it("refreshes an existing timeline probe without hiding its stable graph", async () => {
    let graphCalls = 0;
    const port = stubPort({
      loadGraph: async () => {
        graphCalls += 1;
        return graphCalls === 1 ? graph : null;
      },
    });
    await useRunInspectorStore.getState().probe(port, lookup);
    await useRunInspectorStore.getState().probe(port, lookup, true);
    expect(graphCalls).toBe(2);
    expect(useRunInspectorStore.getState().probes[inspectorKey(lookup)]?.phase).toEqual({
      kind: "available",
      graph,
    });
  });

  it("rejects a late task response after the inspector closes", async () => {
    let resolveTask!: (value: TaskInspectorDetail) => void;
    const deferred = new Promise<TaskInspectorDetail>((resolve) => { resolveTask = resolve; });
    const port = stubPort({ loadTask: async () => snapshot(await deferred) });
    await useRunInspectorStore.getState().probe(port, lookup);
    const opening = useRunInspectorStore.getState().open(port, lookup);
    useRunInspectorStore.getState().close();
    resolveTask(taskDetail);
    await opening;
    expect(useRunInspectorStore.getState().phase.kind).toBe("closed");
  });

  it("rejects late run results after switching sections", async () => {
    let resolveRun!: (value: RunInspectorDetail) => void;
    const deferred = new Promise<RunInspectorDetail>((resolve) => { resolveRun = resolve; });
    const port = stubPort({ loadRun: async () => deferred });
    await open(port);
    const loading = useRunInspectorStore.getState().setSection(port, "run");
    await useRunInspectorStore.getState().setSection(port, "process");
    resolveRun(latest);
    await loading;
    expect(openPhase().section).toBe("process");
    expect(openPhase().runDetail).toBeNull();
  });

  it("only removes terminal access when the current lock allows it", async () => {
    const startWithoutTerminal = vi.fn(async () => ({
      taskId: "task-1", status: "ready", activeRunId: null, version: 2,
    }));
    let allowed = false;
    const port = stubPort({
      startWithoutTerminal,
      loadTask: async () => snapshot({
        ...taskDetail,
        task: {
          ...taskDetail.task, status: "ready", presentationStatus: "waiting_project_lock",
          version: 7, lastRunId: null,
          writeLockBlocker: { task_id: "writer", title: "Writer", paused: true, can_start_without_terminal: allowed },
        },
      }),
    });
    await open(port);
    const store = useRunInspectorStore.getState();
    await store.startWithoutTerminal(port);
    expect(startWithoutTerminal).not.toHaveBeenCalled();
    allowed = true;
    await store.refresh(port);
    await store.startWithoutTerminal(port);
    expect(startWithoutTerminal).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
      ownerUserId: "user-1", taskId: "task-1", expectedVersion: 7,
    }));
    expect(openPhase().action).toBeNull();
  });

  it("shares one graph refresh across launcher and sheet and ignores a stale launcher response", async () => {
    let resolveProbe!: (graph: RunInspectorGraph) => void;
    let resolveRefresh!: (graph: RunInspectorGraph) => void;
    const pendingProbe = new Promise<RunInspectorGraph>((resolve) => { resolveProbe = resolve; });
    const pendingRefresh = new Promise<RunInspectorGraph>((resolve) => { resolveRefresh = resolve; });
    const loadGraph = vi.fn().mockResolvedValueOnce(graph)
      .mockReturnValueOnce(pendingProbe).mockResolvedValue(graph);
    const loadTask = vi.fn().mockResolvedValueOnce(snapshot())
      .mockImplementationOnce(async () => snapshot(taskDetail, await pendingRefresh));
    const port = stubPort({ loadGraph, loadTask });
    const store = useRunInspectorStore.getState();
    await store.probe(port, lookup);
    const late = store.probe(port, lookup, true);
    await store.probe(port, lookup, true);
    await store.open(port, lookup);
    const refreshing = store.refresh(port);
    await store.probe(port, lookup, true);
    await store.refresh(port);
    expect(loadGraph).toHaveBeenCalledTimes(2);
    expect(loadTask).toHaveBeenCalledTimes(2);
    resolveRefresh(graph);
    await refreshing;
    resolveProbe({ ...graph, has_active_tasks: false });
    await late;
    expect(useRunInspectorStore.getState().probes[inspectorKey(lookup)]?.phase).toEqual({ kind: "available", graph });
    store.close();
    await store.probe(port, lookup, true);
    expect(loadGraph).toHaveBeenCalledTimes(3);
  });

  it("does not submit a retry for a dependent that has never run", async () => {
    const retryTask = vi.fn();
    const port = stubPort({
      retryTask,
      loadGraph: async () => ({ ...graph, edges: [
        { kind: "prerequisite", source_task_id: "root", target_task_id: "task-1" },
      ] }),
      loadTask: async () => snapshot({ ...taskDetail, task: { ...taskDetail.task, status: "blocked", canCancel: false, lastRunId: null } }),
    });
    await open(port);
    await useRunInspectorStore.getState().retry(port);
    expect(retryTask).not.toHaveBeenCalled();
  });

  it("cancels during a pending run load and refreshes without accepting the old snapshot", async () => {
    let resolveOld!: (detail: RunInspectorDetail) => void;
    const old = new Promise<RunInspectorDetail>((resolve) => { resolveOld = resolve; });
    const loadRun = vi.fn().mockReturnValueOnce(old).mockResolvedValue({
      ...latest, run: { ...latest.run, status: "cancelled" },
    });
    const port = stubPort({ loadRun });
    await open(port);
    const store = useRunInspectorStore.getState();
    const loading = store.setSection(port, "run");
    const cancelling = store.cancel(port);
    await store.selectTask(port, "task-2");
    await cancelling;
    resolveOld(latest);
    await loading;
    expect(openPhase().selectedTaskId).toBe("task-1");
    expect(openPhase().action).toBeNull();
    expect(openPhase().isLoadingSection).toBe(false);
    expect(openPhase().runDetail?.run.status).toBe("cancelled");
  });

  it("uses the current task version and refreshes after retry", async () => {
    const retryTask = vi.fn(async () => ({
      taskId: "task-1",
      status: "ready",
      activeRunId: "run-2",
      version: 2,
    }));
    const port = stubPort({
      retryTask,
      loadTask: async () => snapshot({ ...taskDetail, task: { ...taskDetail.task, status: "failed", canRetry: true, canCancel: false } }),
    });
    await open(port);
    useRunInspectorStore.getState().setRetryInstruction("use current data");
    await useRunInspectorStore.getState().retry(port);
    expect(retryTask).toHaveBeenCalledWith(expect.objectContaining({
      taskId: "task-1",
      expectedVersion: 1,
      instruction: "use current data",
    }));
    expect(openPhase().retryInstruction).toBe("");
    expect(openPhase().section).toBe("run");
  });
});

function stubPort(overrides: Partial<RunInspectorPort> = {}): RunInspectorPort {
  return {
    loadGraph: async () => graph,
    loadTask: async () => snapshot(),
    loadRun: async () => latest,
    retryTask: async () => ({ taskId: "task-1", status: "ready", activeRunId: "run-2", version: 2 }),
    cancelTask: async () => ({ taskId: "task-1", status: "cancelled", activeRunId: null, version: 2 }),
    startWithoutTerminal: async () => { throw new Error("not used"); },
    restartTask: async () => ({ taskId: "task-1", status: "ready", activeRunId: "run-2", version: 2 }),
    ...overrides,
  };
}

async function open(port: RunInspectorPort) {
  await useRunInspectorStore.getState().probe(port, lookup);
  await useRunInspectorStore.getState().open(port, lookup);
}

function openPhase() {
  const phase = useRunInspectorStore.getState().phase;
  if (phase.kind !== "open") throw new Error("inspector is closed");
  return phase;
}
