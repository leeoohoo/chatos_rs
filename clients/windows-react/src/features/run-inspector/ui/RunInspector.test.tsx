import { inspectorKey } from "../application/graphRefresh";
import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { useRunInspectorStore } from "../application/runInspectorStore";
import type { RunInspectorGraph } from "../domain/runInspector";
import type { RunInspectorPort } from "../ports/RunInspectorPort";
import { RunInspectorLauncher, RunInspectorSheet } from "./RunInspector";

const lookup = {
  ownerUserId: "owner-1",
  conversationId: "conversation-1",
  turnId: "turn-1",
  userMessageId: "message-1",
};

const graph: RunInspectorGraph = {
  has_active_tasks: true,
  root_task_ids: ["task-1"],
  nodes: [{
    task: {
      graph_id: "graph-1",
      owner_user_id: "owner-1",
      source_entity_type: "conversation_turn",
      source_entity_id: "turn-1",
      task_id: "task-1",
      title: "Task",
      model_config_ref: "model-1",
      model_config_revision: "revision-1",
      input: {},
      status: "running",
      active_run_id: "run-1",
      version: 1,
      created_at_unix_ms: 1,
      updated_at_unix_ms: 2,
    },
    display_status: "waiting_confirmation",
    depth: 0,
    is_root: true,
    is_current_message: true,
  }],
  edges: [],
  source_conversation_id: "conversation-1",
  source_turn_id: "turn-1",
  source_user_message_id: "message-1",
};

const liveGraph: RunInspectorGraph = {
  ...graph,
  refresh_policy: {
    has_active_tasks: true, realtime_interval_ms: 60_000, fallback_interval_ms: 2_000,
    empty_retry_interval_ms: 600, empty_retry_limit: 0,
  },
};

function unavailableDetail(graph: RunInspectorGraph) {
  return { graph, selectedTaskId: "task-1", detail: null, error: "offline" };
}

async function advance(ms: number) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}

describe("Run Inspector launcher", () => {
  beforeEach(() => useRunInspectorStore.getState().reset("owner-1"));
  afterEach(() => {
    cleanup();
    vi.useRealTimers();
  });

  it("switches between Host intervals, stops on completion and never polls a closed sheet twice", async () => {
    vi.useFakeTimers();
    const loadGraph = vi.fn().mockResolvedValue(liveGraph);
    const loadTask = vi.fn().mockResolvedValue(unavailableDetail(liveGraph));
    const inspector = { ...port(), loadGraph, loadTask };
    const view = (realtime: boolean) => <>
      <RunInspectorLauncher lookup={lookup} port={inspector} realtime={realtime} />
      <RunInspectorSheet port={inspector} realtime={realtime} />
    </>;
    const ui = render(view(true));
    await advance(0);
    await advance(59_999);
    expect(loadGraph).toHaveBeenCalledTimes(1);
    await advance(1);
    expect(loadGraph).toHaveBeenCalledTimes(2);
    await act(async () => { await useRunInspectorStore.getState().open(inspector, lookup); });
    ui.rerender(view(false));
    await advance(1_999);
    expect(loadGraph).toHaveBeenCalledTimes(2);
    await advance(1);
    expect(loadGraph).toHaveBeenCalledTimes(2);
    expect(loadTask).toHaveBeenCalledTimes(2);
    act(() => useRunInspectorStore.getState().close());
    loadGraph.mockResolvedValue({ ...graph, has_active_tasks: false });
    await advance(2_000);
    await advance(120_000);
    expect(loadGraph).toHaveBeenCalledTimes(3);
  });

  it("waits for a slow read to settle before scheduling a fresh fallback interval", async () => {
    vi.useFakeTimers();
    let finish!: (value: null) => void;
    const pending = new Promise<null>((resolve) => { finish = resolve; });
    const loadGraph = vi.fn().mockResolvedValueOnce(liveGraph).mockReturnValueOnce(pending).mockResolvedValue(liveGraph);
    const inspector = { ...port(), loadGraph };
    const ui = render(<RunInspectorLauncher lookup={lookup} port={inspector} />);
    await advance(0);
    await advance(2_000);
    await advance(12_000);
    expect(loadGraph).toHaveBeenCalledTimes(2);
    await act(async () => finish(null));
    await advance(1_999);
    expect(loadGraph).toHaveBeenCalledTimes(2);
    await advance(1);
    expect(loadGraph).toHaveBeenCalledTimes(3);
    ui.unmount();
    await advance(120_000);
    expect(loadGraph).toHaveBeenCalledTimes(3);
  });

  it("only retries explicitly empty expected graphs and never refills retries on a revision", async () => {
    vi.useFakeTimers();
    const empty = { ...graph, nodes: [], has_active_tasks: false, refresh_policy: {
      ...liveGraph.refresh_policy, has_active_tasks: false, empty_retry_limit: 3,
    } };
    const loadGraph = vi.fn().mockResolvedValue(empty);
    const inspector = { ...port(), loadGraph };
    const view = (expectsGraph: boolean, revision = 1) =>
      <RunInspectorLauncher lookup={lookup} port={inspector} realtime expectsGraph={expectsGraph} revision={revision} />;
    const ui = render(view(false));
    await advance(0);
    await advance(10_000);
    expect(loadGraph).toHaveBeenCalledTimes(1);
    ui.rerender(view(true));
    await advance(599);
    expect(loadGraph).toHaveBeenCalledTimes(1);
    loadGraph.mockRejectedValueOnce(new Error("offline"));
    await advance(1);
    await advance(600);
    await advance(600);
    await advance(60_000);
    expect(loadGraph).toHaveBeenCalledTimes(4);
    ui.rerender(view(true, 2));
    await advance(0);
    await advance(60_000);
    expect(loadGraph).toHaveBeenCalledTimes(5);
  });

  it("matches the owner, conversation and Run, coalescing events during a pending task read", async () => {
    let finish!: (value: RunInspectorGraph) => void;
    const slow = new Promise<RunInspectorGraph>((resolve) => { finish = resolve; });
    const loadTask = vi.fn().mockResolvedValueOnce(unavailableDetail(liveGraph))
      .mockImplementationOnce(async () => unavailableDetail(await slow)).mockResolvedValue(unavailableDetail(liveGraph));
    const inspector = { ...port(), loadGraph: async () => liveGraph, loadTask };
    const store = useRunInspectorStore.getState();
    await store.probe(inspector, lookup, false, 1);
    await store.open(inspector, lookup);
    const view = (revision: number) => <>
      <RunInspectorLauncher lookup={lookup} port={inspector} revision={revision} realtime />
      <RunInspectorSheet port={inspector} realtime />
    </>;
    const ui = render(view(1));
    const signal = (runId = "run-1", owner = "owner-1", conversation = "conversation-1") =>
      store.invalidateRuns(owner, conversation, { runIds: [runId], refreshedTurnIds: [], reconcile: false });
    act(() => {
      signal("other");
      signal("run-1", "other");
      signal("run-1", "owner-1", "other");
    });
    expect(loadTask).toHaveBeenCalledTimes(1);
    act(() => signal());
    expect(loadTask).toHaveBeenCalledTimes(2);
    act(() => { signal(); signal(); });
    ui.rerender(view(2));
    expect(loadTask).toHaveBeenCalledTimes(2);
    await act(async () => finish({ ...graph, has_active_tasks: false }));
    expect(loadTask).toHaveBeenCalledTimes(3);
    ui.rerender(view(3));
    await waitFor(() => expect(loadTask).toHaveBeenCalledTimes(4));
  });

  it("isolates identical message IDs across conversations and rejects a late result after reset", async () => {
    let finish!: (value: RunInspectorGraph) => void;
    const pending = new Promise<RunInspectorGraph>((resolve) => { finish = resolve; });
    const loadGraph = vi.fn().mockResolvedValueOnce(graph).mockReturnValueOnce(pending).mockResolvedValue(null);
    const inspector = { ...port(), loadGraph };
    const store = useRunInspectorStore.getState();
    await store.probe(inspector, lookup, false, 1);
    const next = { ...lookup, conversationId: "new" };
    await store.open(inspector, next);
    expect(useRunInspectorStore.getState().phase.kind).toBe("closed");
    const late = store.probe(inspector, next, false, 1);
    expect(loadGraph).toHaveBeenCalledTimes(2);
    store.reset(lookup.ownerUserId);
    await store.probe(inspector, next, false, 1);
    finish(graph);
    await late;
    expect(useRunInspectorStore.getState().probes[inspectorKey(next)]?.phase?.kind).toBe("unavailable");
  });

  it.each([false, true])("wakes a skipped Turn from a task event (targeted writeback %s)", async (targeted) => {
    const loadGraph = vi.fn().mockResolvedValue(graph);
    const inspector = { ...port(), loadGraph };
    render(<RunInspectorLauncher lookup={lookup} port={inspector} revision={1} hasStoredTaskGraph={false} />);
    expect(loadGraph).not.toHaveBeenCalled();
    expect(screen.queryByRole("button")).toBeNull();
    act(() => useRunInspectorStore.getState().invalidateRuns(lookup.ownerUserId, lookup.conversationId, {
      runIds: [], taskTurnIds: [lookup.turnId], refreshedTurnIds: targeted ? [lookup.turnId] : [], reconcile: false,
    }));
    expect(await screen.findByText("任务 · 等待确认")).toBeVisible();
    expect(loadGraph).toHaveBeenCalledOnce();
  });

  it("rejects a late legacy read after a negative page and retries when the task appears", async () => {
    let finish!: (value: RunInspectorGraph) => void;
    const pending = new Promise<RunInspectorGraph>((resolve) => { finish = resolve; });
    const loadGraph = vi.fn().mockReturnValueOnce(pending).mockResolvedValue(graph);
    const inspector = { ...port(), loadGraph };
    const launcher = (revision: number, known?: boolean) => (
      <RunInspectorLauncher lookup={lookup} port={inspector} revision={revision} hasStoredTaskGraph={known} />
    );
    const view = render(launcher(1));
    view.rerender(launcher(2, false));
    await act(async () => finish(graph));
    expect(loadGraph).toHaveBeenCalledOnce();
    expect(screen.queryByRole("button")).toBeNull();
    view.rerender(launcher(3, true));
    expect(await screen.findByText("任务 · 等待确认")).toBeVisible();
    expect(loadGraph).toHaveBeenCalledTimes(2);
  });

  it("rechecks an empty lookup only when the same turn gets a new revision", async () => {
    const loadGraph = vi.fn().mockResolvedValueOnce(null).mockResolvedValue(graph);
    const inspector = { ...port(), loadGraph };
    const launcher = (revision: number) => (
      <RunInspectorLauncher lookup={{ ...lookup }} port={inspector} revision={revision} />
    );
    const view = render(launcher(1));
    await waitFor(() => expect(useRunInspectorStore.getState().probes[inspectorKey(lookup)]?.phase?.kind)
      .toBe("unavailable"));
    view.rerender(launcher(1));
    expect(loadGraph).toHaveBeenCalledTimes(1);
    view.rerender(launcher(2));
    expect(await screen.findByRole("button", { name: /运行详情/ })).toBeVisible();
    expect(loadGraph).toHaveBeenCalledTimes(2);
  });

  it("ignores a late negative response from a superseded lookup", async () => {
    let finish!: (value: null) => void;
    const pending = new Promise<null>((resolve) => { finish = resolve; });
    const loadGraph = vi.fn().mockReturnValueOnce(pending).mockResolvedValue(graph);
    const inspector = { ...port(), loadGraph };
    const view = render(<RunInspectorLauncher lookup={lookup} port={inspector} revision={1} />);
    view.rerender(<RunInspectorLauncher lookup={lookup} port={inspector} revision={2} />);
    expect(await screen.findByRole("button", { name: /运行详情/ })).toBeVisible();
    await act(async () => { finish(null); });
    expect(screen.getByRole("button", { name: /运行详情/ })).toBeVisible();
  });

  it("uses status and routes from a preview, loading the full inspector only on click", async () => {
    const preview = {
      preferred_task_id: "task-1", display_statuses: ["running", "waiting_confirmation"],
      task_turn_ids: ["turn-1", "dependency"], run_ids: ["run-1"], has_active_tasks: true,
      refresh_policy: liveGraph.refresh_policy,
    };
    const loadGraph = vi.fn().mockResolvedValue(preview);
    const loadTask = vi.fn().mockResolvedValue(unavailableDetail(liveGraph));
    const inspector = { ...port(), loadGraph, loadTask };
    render(<>
      <RunInspectorLauncher lookup={lookup} port={inspector} revision={1} hasStoredTaskGraph realtime />
      <RunInspectorSheet port={inspector} realtime />
    </>);
    expect(await screen.findByText("任务 · 等待确认")).toBeVisible();
    const signal = (runIds: string[], taskTurnIds: string[]) => act(async () => {
      useRunInspectorStore.getState().invalidateRuns(lookup.ownerUserId, lookup.conversationId, {
        runIds, taskTurnIds, refreshedTurnIds: [], reconcile: false,
      });
    });
    await signal(["other"], []);
    expect(loadGraph).toHaveBeenCalledOnce();
    await signal(["run-1"], []);
    await signal([], ["dependency"]);
    expect(loadGraph).toHaveBeenCalledTimes(3);
    expect(loadTask).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole("button", { name: /运行详情/ }));
    expect(await screen.findByRole("button", { name: "Task，等待确认" })).toBeVisible();
    expect(loadTask).toHaveBeenCalledExactlyOnceWith(lookup, "task-1");
    expect(loadGraph).toHaveBeenCalledTimes(3);
  });

  it("shows the task-level confirmation gate in the conversation timeline", async () => {
    render(<RunInspectorLauncher lookup={lookup} port={port()} />);
    expect(await screen.findByText("任务 · 等待确认")).toBeVisible();
    expect(screen.getByRole("button", { name: /任务 · 等待确认.*运行详情/ })).toHaveClass(
      "run-inspector-launcher--attention",
    );
  });

  it("traps focus in the sheet and restores the trigger focus on Escape", async () => {
    const trigger = document.createElement("button");
    document.body.append(trigger);
    trigger.focus();
    const inspectorPort = port();
    await act(async () => {
      await useRunInspectorStore.getState().probe(inspectorPort, lookup);
      await useRunInspectorStore.getState().open(inspectorPort, lookup);
    });
    render(<RunInspectorSheet port={inspectorPort} />);

    await waitFor(() => expect(screen.getByRole("button", { name: "关闭" })).toHaveFocus());
    const dialog = screen.getByRole("dialog", { name: "任务工作区" });
    const focusable = Array.from(dialog.querySelectorAll<HTMLElement>("button:not([disabled])"));
    focusable.at(-1)?.focus();
    fireEvent.keyDown(window, { key: "Tab" });
    expect(focusable[0]).toHaveFocus();
    fireEvent.keyDown(window, { key: "Escape" });
    expect(screen.queryByRole("dialog", { name: "任务工作区" })).not.toBeInTheDocument();
    expect(trigger).toHaveFocus();
    trigger.remove();
  });

  it("uses roving tab focus for inspector sections", async () => {
    const inspectorPort = port();
    await act(async () => {
      await useRunInspectorStore.getState().probe(inspectorPort, lookup);
      await useRunInspectorStore.getState().open(inspectorPort, lookup);
    });
    render(<RunInspectorSheet port={inspectorPort} />);

    const tabs = screen.getAllByRole("tab");
    expect(tabs[0]).toHaveAttribute("tabindex", "0");
    expect(tabs[1]).toHaveAttribute("tabindex", "-1");
    tabs[0].focus();
    fireEvent.keyDown(tabs[0], { key: "ArrowRight" });
    expect(tabs[1]).toHaveFocus();
    fireEvent.keyDown(tabs[1], { key: "End" });
    expect(tabs[3]).toHaveFocus();
  });
});

function port(): RunInspectorPort {
  return {
    loadGraph: async () => graph,
    loadTask: async () => { throw new Error("not used"); },
    loadRun: async () => { throw new Error("not used"); },
    retryTask: async () => { throw new Error("not used"); },
    cancelTask: async () => { throw new Error("not used"); },
    startWithoutTerminal: async () => { throw new Error("not used"); },
    restartTask: async () => { throw new Error("not used"); },
  };
}
