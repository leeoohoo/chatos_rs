import { create } from "zustand";
import type {
  RunInspectorDetail,
  RunInspectorPreview,
  RunInspectorSection,
  TaskInspectorDetail,
} from "../domain/runInspector";
import type { RunInspectorLookup, RunInspectorPort } from "../ports/RunInspectorPort";
import { inspectorKey, invalidateGraphs, observedProbe, type GraphActivity, type GraphProbe } from "./graphRefresh";

export type InspectorAction = "retry" | "cancel" | "restart" | "startWithoutTerminal";

export type OpenInspectorPhase = {
  kind: "open";
  lookup: RunInspectorLookup;
  graph: RunInspectorPreview;
  selectedTaskId: string;
  section: RunInspectorSection;
  taskDetail: TaskInspectorDetail | null;
  runDetail: RunInspectorDetail | null;
  isLoadingTask: boolean;
  isLoadingSection: boolean;
  isLoadingOlder: boolean;
  action: InspectorAction | null;
  retryInstruction: string;
  error: string | null;
  inlineReplyId?: string;
};

export interface InspectorOpenOptions {
  taskId?: string;
  section?: RunInspectorSection;
  inlineReplyId?: string;
}

type InspectorPhase = { kind: "closed" } | OpenInspectorPhase;

interface RunInspectorState {
  ownerUserId: string | null;
  lifecycleId: number;
  probeRequestSequence: number;
  requestSequence: number;
  snapshotRequestId: number;
  paginationRequestId: number;
  mutationRequestId: number;
  probes: Record<string, GraphProbe>;
  invalidateRuns(ownerUserId: string, conversationId: string, activity: GraphActivity): void;
  phase: InspectorPhase;
  probe(port: RunInspectorPort, lookup: RunInspectorLookup, refresh?: boolean,
    revision?: number, hasStoredTaskGraph?: boolean): Promise<void>;
  open(port: RunInspectorPort, lookup: RunInspectorLookup, options?: InspectorOpenOptions): Promise<void>;
  selectTask(port: RunInspectorPort, taskId: string): Promise<void>;
  setSection(port: RunInspectorPort, section: RunInspectorSection): Promise<void>;
  setRetryInstruction(value: string): void;
  loadOlder(port: RunInspectorPort): Promise<void>;
  refresh(port: RunInspectorPort): Promise<void>;
  retry(port: RunInspectorPort): Promise<void>;
  cancel(port: RunInspectorPort): Promise<void>;
  startWithoutTerminal(port: RunInspectorPort): Promise<void>;
  restart(port: RunInspectorPort): Promise<void>;
  close(): void;
  reset(ownerUserId?: string): void;
}

export const useRunInspectorStore = create<RunInspectorState>((set, get) => ({
  ownerUserId: null,
  lifecycleId: 0,
  probeRequestSequence: 0,
  requestSequence: 0,
  snapshotRequestId: 0,
  paginationRequestId: 0,
  mutationRequestId: 0,
  probes: {},
  phase: { kind: "closed" },

  invalidateRuns(ownerUserId, conversationId, activity) {
    const state = get();
    if (state.ownerUserId !== ownerUserId) return;
    const probes = invalidateGraphs(state.probes, conversationId, activity);
    if (probes !== state.probes) set({ probes });
  },

  async probe(port, lookup, refresh = false, revision, hasStoredTaskGraph) {
    if (get().ownerUserId !== lookup.ownerUserId) get().reset(lookup.ownerUserId);
    const current = get();
    const key = inspectorKey(lookup);
    const existing = current.probes[key];
    const changed = revision !== undefined && revision !== existing?.revision;
    const sheetOpen = current.phase.kind === "open" && inspectorKey(current.phase.lookup) === key;
    // Supersede an in-flight negative lookup. A populated graph remains visible
    // while the sheet or launcher consumes one coalesced follow-up request.
    if (existing && (sheetOpen || (existing.requestId && existing.phase.kind === "available"))) {
      if (changed) set({ probes: { ...current.probes, [key]: { ...existing, revision, pending: "refresh" } } });
      return;
    }
    const skipped = existing?.phase.kind === "unavailable" && existing.phase.fromHistory;
    if (!changed && (existing?.requestId || (!refresh && existing && !skipped))) return;
    // Keep a scoped entry so a later task event can wake a previously empty Turn.
    if (!refresh && hasStoredTaskGraph === false && !existing?.expectsGraph
      && !existing?.pending && existing?.phase.kind !== "available") {
      if (!skipped || changed) set({ probes: { ...current.probes, [key]: {
        lookup, revision, requestId: 0, pending: null, phase: { kind: "unavailable", fromHistory: true },
      } } });
      return;
    }
    const requestId = current.probeRequestSequence + 1;
    const entry: GraphProbe = {
      lookup, requestId, revision: revision ?? existing?.revision, pending: null,
      phase: existing?.phase ?? { kind: "loading" }, expectsGraph: existing?.expectsGraph,
    };
    set({ probeRequestSequence: requestId, probes: { ...current.probes, [key]: entry } });
    let graph: RunInspectorPreview | null = null;
    try {
      graph = await port.loadGraph(lookup);
    } catch {
      // Preserve the last stable graph across transient failures.
    }
    if (!acceptsProbe(get, current.lifecycleId, lookup, requestId)) return;
    const latest = get().probes[key];
    const phase = observedProbe(entry.phase, graph, refresh && !existing?.pending);
    const pending = latest.pending === "reconcile" && !(phase.kind === "available" && phase.graph.has_active_tasks)
      ? null : latest.pending;
    set({ probes: { ...get().probes, [key]: { ...latest, requestId: 0, phase, pending } } });
  },

  async open(port, lookup, options) {
    const current = get();
    if (current.ownerUserId !== lookup.ownerUserId) return;
    const key = inspectorKey(lookup);
    const entry = current.probes[key];
    const probe = entry?.phase;
    if (!probe || probe.kind !== "available") return;
    const selectedTaskId = options?.taskId ?? preferredTaskId(probe.graph);
    if (!selectedTaskId) return;
    set({
      // The sheet owns refreshes until close. Ignore any older launcher response.
      probes: { ...current.probes, [key]: {
        ...entry, requestId: 0, pending: entry.requestId ? "refresh" : entry.pending,
      } },
      phase: {
        kind: "open",
        lookup,
        graph: probe.graph,
        selectedTaskId,
        section: options?.section ?? "detail",
        inlineReplyId: options?.inlineReplyId,
        taskDetail: null,
        runDetail: null,
        isLoadingTask: false,
        isLoadingSection: false,
        isLoadingOlder: false,
        action: null,
        retryInstruction: "",
        error: null,
      },
    });
    await get().selectTask(port, selectedTaskId);
  },

  async selectTask(port, taskId) {
    const current = get();
    if (current.phase.kind !== "open" || current.phase.action) return;
    const requestId = nextRequest(current);
    const phase = current.phase;
    const key = inspectorKey(phase.lookup);
    const reading = current.probes[key];
    const previous = phase.taskDetail;
    const retain = matchesTask(phase.graph, taskId, previous);
    set({
      requestSequence: requestId,
      snapshotRequestId: requestId,
      paginationRequestId: 0,
      phase: {
        ...phase,
        selectedTaskId: taskId,
        taskDetail: retain ? previous : null,
        runDetail: retain ? phase.runDetail : null,
        isLoadingTask: !retain,
        isLoadingSection: false,
        isLoadingOlder: false,
        retryInstruction: phase.selectedTaskId === taskId ? phase.retryInstruction : "",
        error: null,
      },
    });
    try {
      // One scoped native read supplies the graph and its selected Task together.
      const snapshot = await port.loadTask(phase.lookup, taskId);
      if (!acceptsSnapshot(get, requestId, taskId)) return;
      if (phase.inlineReplyId && snapshot && snapshot.selectedTaskId !== taskId) {
        set((state) => ({
          snapshotRequestId: 0,
          phase: state.phase.kind === "open" ? {
            ...state.phase, taskDetail: null, runDetail: null, isLoadingTask: false,
            error: "当前回复对应的任务已不可用，请打开任务工作区查看其他任务。",
          } : state.phase,
        }));
        return;
      }
      const graph = snapshot?.graph ?? phase.graph;
      const selected = snapshot?.selectedTaskId ?? taskId;
      const detail = snapshot?.detail ?? (matchesTask(graph, selected, previous) ? previous : null);
      const runId = detail?.task.lastRunId;
      const reloadRunId = getOpenPhase(get)?.section === "run" && snapshot?.detail ? runId : null;
      set((state) => {
        // A superseded read must not consume a later invalidation.
        const latest = state.probes[key];
        return {
          probes: { ...state.probes, [key]: {
            ...latest, pending: latest === reading ? null : latest.pending, phase: { kind: "available", graph },
          } },
          snapshotRequestId: reloadRunId ? requestId : 0,
          phase: state.phase.kind === "open"
            ? {
                ...state.phase, graph, selectedTaskId: selected, taskDetail: detail,
                runDetail: state.phase.runDetail?.run.runId === runId ? state.phase.runDetail : null,
                isLoadingTask: false,
                retryInstruction: selected === taskId ? state.phase.retryInstruction : "",
                error: snapshot?.error ?? (detail ? null : "暂时没有找到对应的任务。"),
              }
            : state.phase,
        };
      });
      if (reloadRunId) await loadRunSnapshot(set, get, port, requestId, selected, reloadRunId);
    } catch (error) {
      if (!acceptsSnapshot(get, requestId, taskId)) return;
      set((state) => ({
        probes: state.probes[key] === reading
          ? { ...state.probes, [key]: { ...reading, pending: null } } : state.probes,
        snapshotRequestId: 0,
        phase: state.phase.kind === "open"
          ? { ...state.phase, isLoadingTask: false, isLoadingSection: false, error: errorMessage(error) }
          : state.phase,
      }));
    }
  },

  async setSection(port, section) {
    const current = get();
    if (current.phase.kind !== "open" || current.phase.section === section || current.phase.action) return;
    if (!current.phase.taskDetail) {
      const taskId = current.phase.selectedTaskId;
      set({ phase: { ...current.phase, section } });
      await get().selectTask(port, taskId);
      return;
    }
    const requestId = nextRequest(current);
    const phase = current.phase;
    const runId = phase.taskDetail?.task.lastRunId ?? null;
    set({
      requestSequence: requestId,
      snapshotRequestId: section === "run" && runId ? requestId : 0,
      paginationRequestId: 0,
      phase: {
        ...phase,
        section,
        runDetail: section === "run" ? phase.runDetail : null,
        isLoadingSection: section === "run" && runId != null,
        isLoadingOlder: false,
        error: null,
      },
    });
    if (section === "run" && runId) {
      await loadRunSnapshot(set, get, port, requestId, phase.selectedTaskId, runId);
    }
  },

  setRetryInstruction(value) {
    set((state) => ({
      phase: state.phase.kind === "open"
        ? { ...state.phase, retryInstruction: value.slice(0, 8_000) }
        : state.phase,
    }));
  },

  async loadOlder(port) {
    const current = get();
    if (current.phase.kind !== "open" || current.phase.action || current.snapshotRequestId || !current.phase.runDetail
      || current.phase.isLoadingOlder || !current.phase.runDetail.eventsHasMore) return;
    const requestId = nextRequest(current);
    const taskId = current.phase.selectedTaskId;
    const detail = current.phase.runDetail;
    set({
      requestSequence: requestId,
      paginationRequestId: requestId,
      phase: { ...current.phase, isLoadingOlder: true, error: null },
    });
    try {
      const page = await port.loadRun(
        current.phase.lookup.ownerUserId,
        detail.run.runId,
        detail.nextOffset,
      );
      if (!acceptsPagination(get, requestId, taskId, detail.run.runId)) return;
      const eventIds = new Set(detail.events.map((event) => event.eventId));
      const merged = {
        ...page,
        events: [...detail.events, ...page.events.filter((event) => !eventIds.has(event.eventId))],
      };
      set((state) => ({
        paginationRequestId: 0,
        phase: state.phase.kind === "open"
          ? { ...state.phase, runDetail: merged, isLoadingOlder: false }
          : state.phase,
      }));
    } catch (error) {
      if (!acceptsPagination(get, requestId, taskId, detail.run.runId)) return;
      set((state) => ({
        paginationRequestId: 0,
        phase: state.phase.kind === "open"
          ? { ...state.phase, isLoadingOlder: false, error: errorMessage(error) }
          : state.phase,
      }));
    }
  },

  async refresh(port) {
    const current = get();
    if (current.phase.kind !== "open" || current.phase.action || current.snapshotRequestId
      || current.phase.isLoadingTask || current.phase.isLoadingSection
      || current.phase.isLoadingOlder) return;
    await current.selectTask(port, current.phase.selectedTaskId);
  },

  async retry(port) {
    await mutateSelected(set, get, port, "retry");
  },

  async cancel(port) {
    await mutateSelected(set, get, port, "cancel");
  },

  async startWithoutTerminal(port) {
    await mutateSelected(set, get, port, "startWithoutTerminal");
  },

  async restart(port) {
    await mutateSelected(set, get, port, "restart");
  },

  close() {
    set((state) => ({
      requestSequence: state.requestSequence + 1,
      snapshotRequestId: 0,
      paginationRequestId: 0,
      mutationRequestId: 0,
      phase: { kind: "closed" },
    }));
  },

  reset(ownerUserId = "") {
    set((state) => ({
      ownerUserId: ownerUserId.trim() || null,
      lifecycleId: state.lifecycleId + 1,
      probeRequestSequence: state.probeRequestSequence + 1,
      requestSequence: state.requestSequence + 1,
      snapshotRequestId: 0,
      paginationRequestId: 0,
      mutationRequestId: 0,
      probes: {},
      phase: { kind: "closed" },
    }));
  },
}));

type SetState = Parameters<typeof useRunInspectorStore.setState>[0] extends infer _Value
  ? (value: Partial<RunInspectorState> | ((state: RunInspectorState) => Partial<RunInspectorState>)) => void
  : never;
type GetState = () => RunInspectorState;

async function loadRunSnapshot(
  set: SetState,
  get: GetState,
  port: RunInspectorPort,
  requestId: number,
  taskId: string,
  runId: string,
) {
  set((state) => ({
    phase: state.phase.kind === "open"
      ? { ...state.phase, isLoadingSection: true }
      : state.phase,
  }));
  try {
    const phase = getOpenPhase(get)!;
    const visible = phase.runDetail?.run.runId === runId ? phase.runDetail.events.length : undefined;
    const detail = await port.loadRun(phase.lookup.ownerUserId, runId, 0, visible);
    if (!acceptsSnapshot(get, requestId, taskId)
      || getOpenPhase(get)?.section !== "run") return;
    set((state) => ({
      snapshotRequestId: 0,
      phase: state.phase.kind === "open"
        ? { ...state.phase, runDetail: detail, isLoadingSection: false, error: null }
        : state.phase,
    }));
  } catch (error) {
    if (!acceptsSnapshot(get, requestId, taskId)
      || getOpenPhase(get)?.section !== "run") return;
    set((state) => ({
      snapshotRequestId: 0,
      phase: state.phase.kind === "open"
        ? { ...state.phase, isLoadingSection: false, error: errorMessage(error) }
        : state.phase,
    }));
  }
}

async function mutateSelected(
  set: SetState,
  get: GetState,
  port: RunInspectorPort,
  action: InspectorAction,
) {
  const current = get();
  if (current.phase.kind !== "open" || current.phase.action || !current.phase.taskDetail) return;
  const phase = current.phase;
  const taskDetail = current.phase.taskDetail;
  if (phase.selectedTaskId !== taskDetail.task.taskId) return;
  if (action === "startWithoutTerminal" && !taskDetail.task.writeLockBlocker?.can_start_without_terminal) return;
  if (action === "retry" && !taskDetail.task.canRetry) return;
  if (action === "cancel" && !taskDetail.task.canCancel) return;
  if (action === "restart" && !taskDetail.task.canForceRestart) return;
  const requestId = nextRequest(current);
  const request = {
    ownerUserId: phase.lookup.ownerUserId,
    taskId: phase.selectedTaskId,
    expectedVersion: taskDetail.task.version,
    instruction: action === "retry" ? phase.retryInstruction : undefined,
    reason: action === "cancel"
      ? "user requested cancellation from task inspector"
      : action === "restart" ? "user requested recovery from task inspector" : undefined,
  };
  set({
    requestSequence: requestId,
    mutationRequestId: requestId,
    snapshotRequestId: 0,
    paginationRequestId: 0,
    // Superseded reads cannot clear their own loading flags after the IDs reset.
    phase: { ...phase, action, isLoadingSection: false, isLoadingOlder: false, error: null },
  });
  try {
    if (action === "retry") await port.retryTask(request);
    else if (action === "cancel") await port.cancelTask(request);
    else if (action === "startWithoutTerminal") await port.startWithoutTerminal(request);
    else await port.restartTask(request);
    if (!acceptsMutation(get, requestId, phase.selectedTaskId)) return;
    set((state) => ({
      mutationRequestId: 0,
      phase: state.phase.kind === "open"
        ? {
            ...state.phase,
            action: null,
            taskDetail: null,
            runDetail: null,
            retryInstruction: action === "retry" ? "" : state.phase.retryInstruction,
            section: action === "retry" || action === "restart" ? "run" : state.phase.section,
          }
        : state.phase,
    }));
    await get().refresh(port);
  } catch (error) {
    if (!acceptsMutation(get, requestId, phase.selectedTaskId)) return;
    set((state) => ({
      mutationRequestId: 0,
      phase: state.phase.kind === "open"
        ? { ...state.phase, action: null, error: errorMessage(error) }
        : state.phase,
    }));
  }
}

function preferredTaskId(graph: RunInspectorPreview) {
  if (!("nodes" in graph)) return graph.preferred_task_id;
  const selected = graph.nodes.find((node) => node.task.task_id === graph.preferred_task_id)
    ?? graph.nodes.find((node) => node.is_current_message)
    ?? graph.nodes.find((node) => node.is_root)
    ?? graph.nodes[0];
  return selected?.task.task_id;
}

function matchesTask(graph: RunInspectorPreview, taskId: string, detail: TaskInspectorDetail | null) {
  return detail?.task.taskId === taskId && "nodes" in graph && graph.nodes.some(({ task }) =>
    task.task_id === taskId && task.version === detail.task.version
    && (task.active_run_id ?? task.terminal_run_id ?? null) === detail.task.lastRunId);
}

function nextRequest(state: RunInspectorState) {
  return state.requestSequence + 1;
}

function getOpenPhase(get: GetState) {
  const phase = get().phase;
  return phase.kind === "open" ? phase : null;
}

function acceptsLifecycle(get: GetState, lifecycleId: number, ownerUserId: string) {
  const state = get();
  return state.lifecycleId === lifecycleId && state.ownerUserId === ownerUserId;
}

function acceptsProbe(
  get: GetState,
  lifecycleId: number,
  lookup: RunInspectorLookup,
  requestId: number,
) {
  const state = get();
  return acceptsLifecycle(get, lifecycleId, lookup.ownerUserId)
    && state.probes[inspectorKey(lookup)]?.requestId === requestId;
}

function acceptsSnapshot(get: GetState, requestId: number, taskId: string) {
  const state = get();
  return state.snapshotRequestId === requestId
    && state.phase.kind === "open"
    && state.phase.selectedTaskId === taskId;
}

function acceptsPagination(get: GetState, requestId: number, taskId: string, runId: string) {
  const state = get();
  return state.paginationRequestId === requestId
    && state.phase.kind === "open"
    && state.phase.selectedTaskId === taskId
    && state.phase.section === "run"
    && state.phase.runDetail?.run.runId === runId;
}

function acceptsMutation(get: GetState, requestId: number, taskId: string) {
  const state = get();
  return state.mutationRequestId === requestId
    && state.phase.kind === "open"
    && state.phase.selectedTaskId === taskId;
}

function errorMessage(error: unknown) {
  if (error instanceof Error && error.message.trim()) return error.message;
  if (typeof error === "string" && error.trim()) return error;
  return "任务检查器加载失败。";
}
