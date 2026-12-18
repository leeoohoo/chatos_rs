import { useEffect } from "react";
import { inspectorKey, pollDelay } from "../application/graphRefresh";
import { useRunInspectorStore } from "../application/runInspectorStore";
import type { RunInspectorLookup, RunInspectorPort } from "../ports/RunInspectorPort";

// Both views share one pending invalidation per graph. While a snapshot,
// pagination or mutation is busy the next event waits for the read to finish.
export function useGraphRefresh(
  port: RunInspectorPort,
  lookup: RunInspectorLookup | undefined,
  sheet: boolean,
  realtime: boolean,
  expectsGraph = false,
) {
  const key = lookup && inspectorKey(lookup);
  const entry = useRunInspectorStore((s) => key ? s.probes[key] : undefined);
  const open = useRunInspectorStore((s) => s.phase.kind === "open" && inspectorKey(s.phase.lookup) === key);
  const probe = entry?.phase;
  const pending = entry?.pending;
  const sheetBusy = useRunInspectorStore((s) => sheet
    && Boolean(s.snapshotRequestId || s.paginationRequestId || s.mutationRequestId));
  const busy = sheet ? sheetBusy : Boolean(entry?.requestId);
  const retry = probe?.kind === "unavailable" && (expectsGraph || entry?.expectsGraph) && probe.remaining;
  const delay = probe?.kind === "available"
    ? pollDelay(probe.graph, realtime)
    : retry ? probe.retryInterval : undefined;

  useEffect(() => {
    if (!key || !entry || sheet !== open || busy) return;
    // Each completed read replaces its entry, including errors and stable
    // snapshots. A timer belongs only to the entry that scheduled it.
    const run = () => {
      const state = useRunInspectorStore.getState();
      if (state.probes[key] !== entry) return;
      if (sheet) {
        if (state.phase.kind !== "open" || inspectorKey(state.phase.lookup) !== key) return;
        void state.refresh(port);
      } else {
        void state.probe(port, entry.lookup, true);
      }
    };
    if (pending) return run();
    if (delay === undefined) return;
    const timer = window.setTimeout(run, delay);
    return () => window.clearTimeout(timer);
  }, [key, entry, sheet, open, busy, pending, delay, port]);
  return probe;
}
