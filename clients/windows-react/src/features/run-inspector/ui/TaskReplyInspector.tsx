import { RequirementButton } from "../../requirement-surveys/ui/RequirementButton";
import { useEffect, useId, useRef, useState } from "react";
import { inspectorKey } from "../application/graphRefresh";
import { useRunInspectorStore } from "../application/runInspectorStore";
import type { RunInspectorLookup, RunInspectorPort } from "../ports/RunInspectorPort";
import { InspectorState, statusLabel, TaskDetailSection, TaskProcessSection } from "./RunInspectorSections";
import { useGraphRefresh } from "./useGraphRefresh";
import "./taskReplyInspector.css";

type ReplySection = "process" | "detail";
const sections: Array<{ id: ReplySection; label: string; symbol: string }> = [
  { id: "process", label: "执行过程", symbol: "⌁" },
  { id: "detail", label: "任务详情", symbol: "▤" },
];

export function TaskReplyInspector({ lookup, taskId, replyId, revision, port, realtime = false }: {
  lookup: RunInspectorLookup;
  taskId: string;
  replyId: string;
  revision?: number;
  port: RunInspectorPort;
  realtime?: boolean;
}) {
  const phase = useRunInspectorStore((state) => state.phase);
  const probe = useRunInspectorStore((state) => state.probe);
  const graphPending = useRunInspectorStore((state) => {
    const entry = state.probes[inspectorKey(lookup)];
    return Boolean(entry?.requestId && entry.phase.kind !== "available");
  });
  const active = phase.kind === "open" && phase.inlineReplyId === replyId
    && inspectorKey(phase.lookup) === inspectorKey(lookup) && phase.selectedTaskId === taskId;
  const [opening, setOpening] = useState<ReplySection | null>(null);
  const [error, setError] = useState<string | null>(null);
  const request = useRef(0);
  const buttons = useRef<Partial<Record<ReplySection, HTMLButtonElement | null>>>({});
  const panelId = useId();
  useGraphRefresh(port, active ? lookup : undefined, true, realtime);

  useEffect(() => {
    void probe(port, lookup, false, revision);
  }, [port, probe, revision, lookup.ownerUserId, lookup.conversationId, lookup.turnId, lookup.userMessageId]);

  useEffect(() => {
    setOpening(null);
    setError(null);
    return () => {
      request.current += 1;
      const state = useRunInspectorStore.getState();
      if (state.phase.kind === "open" && state.phase.inlineReplyId === replyId
        && state.phase.selectedTaskId === taskId && inspectorKey(state.phase.lookup) === inspectorKey(lookup)) state.close();
    };
  }, [taskId, replyId, lookup.ownerUserId, lookup.conversationId, lookup.turnId, lookup.userMessageId]);

  async function toggle(section: ReplySection) {
    const state = useRunInspectorStore.getState();
    if (active) {
      if (phase.section === section) state.close();
      else await state.setSection(port, section);
      return;
    }
    const identity = ++request.current;
    setOpening(section);
    setError(null);
    if (state.probes[inspectorKey(lookup)]?.phase.kind !== "available") {
      await state.probe(port, lookup, true);
    }
    if (request.current !== identity) return;
    const latest = useRunInspectorStore.getState();
    if (latest.probes[inspectorKey(lookup)]?.phase.kind !== "available") {
      setError("暂时无法读取这个任务，请稍后重试。");
      setOpening(null);
      return;
    }
    await latest.open(port, lookup, { taskId, section, inlineReplyId: replyId });
    if (request.current === identity) setOpening(null);
  }

  function collapse() {
    if (!active) return;
    useRunInspectorStore.getState().close();
    buttons.current[phase.section === "process" ? "process" : "detail"]?.focus();
  }

  return (
    <div className="task-reply-inspector">
      <div aria-label="任务回复操作" className="task-reply-inspector__actions">
        {sections.map((section) => (
          <button aria-controls={panelId} aria-expanded={active && phase.section === section.id}
            className={active && phase.section === section.id ? "is-selected" : undefined}
            disabled={opening != null || graphPending || (active && phase.action != null)} key={section.id}
            onClick={() => void toggle(section.id)} ref={(element) => { buttons.current[section.id] = element; }}
            title={active && phase.section === section.id ? "再次点击收起" : "在当前消息下方展开"} type="button">
            <span aria-hidden="true">{section.symbol}</span>{section.label}
          </button>
        ))}
        {opening && !active ? <span role="status">正在读取任务…</span> : null}
      </div>
      {error ? <p className="history-error" role="alert">{error}</p> : null}
      {active && phase.kind === "open" ? (
        <section aria-label={phase.section === "process" ? "执行过程" : "任务详情"}
          aria-busy={phase.isLoadingTask} className="task-reply-inspector__panel" id={panelId}
          onKeyDown={(event) => { if (event.key === "Escape") { event.preventDefault(); event.stopPropagation(); collapse(); } }}>
          <header>
            {phase.section === "process" && <RequirementButton scope={{ source_task_id: taskId }} />}
            <div><strong>{phase.taskDetail?.task.title ?? "任务"}</strong>
              <small>{phase.taskDetail ? statusLabel(phase.taskDetail.task.presentationStatus) : "正在读取…"}</small></div>
            <div className="task-reply-inspector__panel-actions">
              <button disabled={phase.action != null} onClick={() => void useRunInspectorStore.getState().open(port, lookup, {
                taskId, section: phase.section,
              })} type="button">完整任务工作区</button>
              <button aria-label="收起任务详情或执行过程" onClick={collapse} type="button">收起</button>
            </div>
          </header>
          {phase.error ? <div className="inspector-error" role="alert">{phase.error}
            <button onClick={() => void useRunInspectorStore.getState().refresh(port)} type="button">重新加载</button>
          </div> : null}
          <div className="task-reply-inspector__content">
            {phase.isLoadingTask && !phase.taskDetail ? <InspectorState loading message="正在读取任务…" />
              : !phase.taskDetail ? <InspectorState message="任务详情暂时不可用。" />
                : phase.section === "process" ? <TaskProcessSection phase={phase} />
                  : <TaskDetailSection phase={phase}
                    onStartWithoutTerminal={() => void useRunInspectorStore.getState().startWithoutTerminal(port)} />}
          </div>
        </section>
      ) : null}
    </div>
  );
}
