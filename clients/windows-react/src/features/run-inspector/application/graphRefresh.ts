import type { RunInspectorPreview } from "../domain/runInspector";
import type { RunInspectorLookup } from "../ports/RunInspectorPort";

export type ProbePhase =
  | { kind: "loading" }
  | { kind: "unavailable"; fromHistory?: boolean; remaining?: number; retryInterval?: number }
  | { kind: "available"; graph: RunInspectorPreview };

export function inspectorKey(lookup: RunInspectorLookup) {
  return JSON.stringify([lookup.ownerUserId, lookup.conversationId, lookup.turnId, lookup.userMessageId]);
}

export function observedProbe(
  previous: ProbePhase | undefined,
  graph: RunInspectorPreview | null,
  retry: boolean,
): ProbePhase {
  if (graph && ("nodes" in graph ? graph.nodes.length : graph.preferred_task_id)) {
    return { kind: "available", graph };
  }
  if (previous?.kind === "available") return previous;
  // A not-found lookup is not an explicit empty graph. A failed recovery
  // still consumes one attempt and never restores the initial budget.
  const empty = previous?.kind === "unavailable" ? previous : undefined;
  const policy = graph?.refresh_policy;
  if (!policy && empty?.remaining === undefined) return { kind: "unavailable" };
  const limit = policy?.empty_retry_limit ?? empty?.remaining ?? 0;
  const remaining = Math.min(limit, empty?.remaining ?? limit);
  return {
    kind: "unavailable",
    remaining: Math.max(0, remaining - Number(retry)),
    retryInterval: policy?.empty_retry_interval_ms ?? empty?.retryInterval,
  };
}

export function pollDelay(graph: RunInspectorPreview, realtime: boolean) {
  if (!graph.has_active_tasks) return undefined;
  const policy = graph.refresh_policy;
  // Older Tauri builds cannot route individual Runs or provide the Host policy.
  if (!policy) return 2_000;
  return realtime ? policy.realtime_interval_ms : policy.fallback_interval_ms;
}

export interface GraphProbe {
  lookup: RunInspectorLookup;
  phase: ProbePhase;
  requestId: number;
  revision?: number;
  pending: "refresh" | "reconcile" | null;
  expectsGraph?: boolean;
}

export interface GraphActivity {
  runIds: string[];
  taskTurnIds?: string[];
  refreshedTurnIds: string[];
  reconcile: boolean;
}

export function invalidateGraphs(
  probes: Record<string, GraphProbe>,
  conversationId: string,
  activity: GraphActivity,
) {
  const runs = new Set(activity.runIds);
  const turns = new Set(activity.refreshedTurnIds);
  const taskTurns = new Set(activity.taskTurnIds);
  let next = probes;
  for (const [key, entry] of Object.entries(probes)) {
    const { lookup, phase } = entry;
    if (lookup.conversationId !== conversationId) continue;
    const taskStarted = taskTurns.has(lookup.turnId);
    // A targeted merge increments the launcher's revision. A task event must
    // still wake a skipped lookup if history did not yet see that task.
    if (turns.has(lookup.turnId) && !(taskStarted && phase.kind === "unavailable" && phase.fromHistory)) continue;
    const graph = phase.kind === "available" ? phase.graph : undefined;
    const turnChanged = (id: string) => turns.has(id) || taskTurns.has(id);
    const changed = taskStarted || (graph && ("run_ids" in graph
      ? graph.run_ids.some((id) => runs.has(id)) || graph.task_turn_ids.some(turnChanged)
      : graph.nodes.some(({ task }) =>
        (task.active_run_id && runs.has(task.active_run_id))
        || (task.terminal_run_id && runs.has(task.terminal_run_id))
        || (task.source_entity_type === "conversation_turn" && turnChanged(task.source_entity_id)))));
    // The subscription can be established before the initial graph is returned.
    // Reconcile only active graphs once the pending lookup completes.
    if (!changed && !(activity.reconcile && (graph?.has_active_tasks || entry.requestId))) continue;
    if (next === probes) next = { ...probes };
    next[key] = {
      ...entry,
      pending: changed || entry.pending === "refresh" ? "refresh" : "reconcile",
      expectsGraph: taskStarted || entry.expectsGraph,
    };
  }
  return next;
}
