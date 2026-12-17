import { useEffect, useRef } from "react";
import { useRunInspectorStore } from "../application/runInspectorStore";
import {
  isTaskAttentionStatus,
  primaryTaskDisplayStatus,
  type RunInspectorSection,
} from "../domain/runInspector";
import type { RunInspectorLookup, RunInspectorPort } from "../ports/RunInspectorPort";
import { InspectorHeaderActions, InspectorRecoveryActions } from "./RunInspectorActions";
import {
  InspectorState,
  statusLabel,
  TaskDetailSection,
  TaskCapabilitiesSection,
  TaskProcessSection,
  TaskRunSection,
} from "./RunInspectorSections";

const POLL_INTERVAL_MILLISECONDS = 1_500;
const sections: Array<{ id: RunInspectorSection; label: string }> = [
  { id: "detail", label: "任务详情" },
  { id: "process", label: "执行过程" },
  { id: "capabilities", label: "插件与工具" },
  { id: "run", label: "运行详情" },
];

export function RunInspectorLauncher({
  lookup,
  port,
}: {
  lookup: RunInspectorLookup;
  port: RunInspectorPort;
}) {
  const phase = useRunInspectorStore((state) => state.probes[lookup.userMessageId]);
  const sheetOpen = useRunInspectorStore((state) =>
    state.phase.kind === "open" && state.phase.lookup.userMessageId === lookup.userMessageId);
  const probe = useRunInspectorStore((state) => state.probe);
  const open = useRunInspectorStore((state) => state.open);

  useEffect(() => {
    void probe(port, lookup);
  }, [lookup.conversationId, lookup.ownerUserId, lookup.turnId, lookup.userMessageId, port, probe]);

  const shouldPoll = !sheetOpen && phase?.kind === "available" && phase.graph.has_active_tasks;
  useEffect(() => {
    if (!shouldPoll) return;
    const timer = window.setInterval(() => {
      void probe(port, lookup, true);
    }, POLL_INTERVAL_MILLISECONDS);
    return () => window.clearInterval(timer);
  }, [lookup.conversationId, lookup.ownerUserId, lookup.turnId, lookup.userMessageId, shouldPoll, port, probe]);

  if (phase?.kind !== "available") return null;
  const displayStatus = primaryTaskDisplayStatus(phase.graph);
  return (
    <button
      className={`run-inspector-launcher ${displayStatus && isTaskAttentionStatus(displayStatus) ? "run-inspector-launcher--attention" : ""}`}
      onClick={() => void open(port, lookup)}
      type="button"
    >
      <span aria-hidden="true">⌁</span>
      {displayStatus ? <strong>任务 · {statusLabel(displayStatus)}</strong> : null}
      运行详情
    </button>
  );
}

export function RunInspectorSheet({ port }: { port: RunInspectorPort }) {
  const phase = useRunInspectorStore((state) => state.phase);
  const close = useRunInspectorStore((state) => state.close);
  const selectTask = useRunInspectorStore((state) => state.selectTask);
  const setSection = useRunInspectorStore((state) => state.setSection);
  const setRetryInstruction = useRunInspectorStore((state) => state.setRetryInstruction);
  const loadOlder = useRunInspectorStore((state) => state.loadOlder);
  const refresh = useRunInspectorStore((state) => state.refresh);
  const retry = useRunInspectorStore((state) => state.retry);
  const cancel = useRunInspectorStore((state) => state.cancel);
  const startWithoutTerminal = useRunInspectorStore((state) => state.startWithoutTerminal);
  const restart = useRunInspectorStore((state) => state.restart);
  const closeButtonRef = useRef<HTMLButtonElement>(null);
  const dialogRef = useRef<HTMLElement>(null);
  const previousFocusRef = useRef<HTMLElement | null>(null);
  const tabRefs = useRef<Partial<Record<RunInspectorSection, HTMLButtonElement | null>>>({});
  const pollingKey = phase.kind === "open" && phase.graph.has_active_tasks
    ? `${phase.lookup.userMessageId}:${phase.selectedTaskId}`
    : null;

  useEffect(() => {
    if (!pollingKey) return;
    const timer = window.setInterval(() => {
      void refresh(port);
    }, POLL_INTERVAL_MILLISECONDS);
    return () => window.clearInterval(timer);
  }, [pollingKey, port, refresh]);

  useEffect(() => {
    if (phase.kind !== "open") return;
    previousFocusRef.current = document.activeElement instanceof HTMLElement
      ? document.activeElement
      : null;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        event.preventDefault();
        close();
        return;
      }
      if (event.key !== "Tab") return;
      const focusable = dialogRef.current?.querySelectorAll<HTMLElement>(
        "button:not([disabled]), input:not([disabled]), textarea:not([disabled]), select:not([disabled]), [tabindex]:not([tabindex=\"-1\"])",
      );
      if (!focusable?.length) return;
      const first = focusable[0];
      const last = focusable[focusable.length - 1];
      if (event.shiftKey && document.activeElement === first) {
        event.preventDefault();
        last.focus();
      } else if (!event.shiftKey && document.activeElement === last) {
        event.preventDefault();
        first.focus();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    closeButtonRef.current?.focus();
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      previousFocusRef.current?.focus();
      previousFocusRef.current = null;
    };
  }, [close, phase.kind]);

  if (phase.kind !== "open") return null;
  const selected = phase.taskDetail?.task;
  return (
    <div className="inspector-backdrop" role="presentation" onMouseDown={close}>
      <section
        aria-label="任务工作区"
        aria-modal="true"
        className="run-inspector"
        onMouseDown={(event) => event.stopPropagation()}
        ref={dialogRef}
        role="dialog"
      >
        <header className="run-inspector__header">
          <div>
            <p className="eyebrow">TASK WORKSPACE</p>
            <h2>任务工作区</h2>
          </div>
          <div className="run-inspector__header-actions">
            <InspectorHeaderActions phase={phase} onCancel={() => void cancel(port)} />
            <button aria-label="关闭" className="inspector-close" onClick={close} ref={closeButtonRef} type="button">×</button>
          </div>
        </header>
        <div className="run-inspector__body">
          <nav className="run-task-list" aria-label="任务列表">
            {phase.graph.nodes.map(({ task, display_status: displayStatus, depth }) => (
              <button
                className={[
                  "run-task",
                  task.task_id === phase.selectedTaskId ? "run-task--active" : "",
                  isTaskAttentionStatus(displayStatus) ? "run-task--attention" : "",
                ].filter(Boolean).join(" ")}
                aria-current={task.task_id === phase.selectedTaskId ? "true" : undefined}
                aria-label={`${task.title}，${statusLabel(displayStatus)}`}
                disabled={phase.action != null}
                key={task.task_id}
                onClick={() => void selectTask(port, task.task_id)}
                style={{ paddingLeft: 10 + Math.min(depth, 4) * 12 }}
                type="button"
              >
                <strong>{task.title}</strong>
                <span>{statusLabel(displayStatus)}</span>
              </button>
            ))}
          </nav>
          <div className="run-detail">
            <div className="run-detail__summary">
              <div>
                <h3>{selected?.title ?? phase.graph.nodes.find(({ task }) => task.task_id === phase.selectedTaskId)?.task.title ?? "任务"}</h3>
                <p>{statusLabel(selected?.presentationStatus ?? "loading")}</p>
              </div>
              {phase.taskDetail?.run ? (
                <span className="run-iteration">
                  {phase.taskDetail.run.iteration} / {phase.taskDetail.run.maxIterations}
                </span>
              ) : null}
            </div>
            <div className="inspector-segmented" role="tablist" aria-label="检查内容">
              {sections.map((section) => (
                <button
                  aria-controls={`run-inspector-panel-${section.id}`}
                  aria-selected={phase.section === section.id}
                  className={phase.section === section.id ? "is-selected" : undefined}
                  disabled={phase.action != null}
                  id={`run-inspector-tab-${section.id}`}
                  key={section.id}
                  onClick={() => void setSection(port, section.id)}
                  onKeyDown={(event) => {
                    const currentIndex = sections.findIndex((item) => item.id === section.id);
                    const targetIndex = event.key === "ArrowRight"
                      ? (currentIndex + 1) % sections.length
                      : event.key === "ArrowLeft"
                        ? (currentIndex - 1 + sections.length) % sections.length
                        : event.key === "Home"
                          ? 0
                          : event.key === "End"
                            ? sections.length - 1
                            : -1;
                    if (targetIndex < 0) return;
                    event.preventDefault();
                    const target = sections[targetIndex];
                    tabRefs.current[target.id]?.focus();
                    void setSection(port, target.id);
                  }}
                  ref={(element) => { tabRefs.current[section.id] = element; }}
                  role="tab"
                  tabIndex={phase.section === section.id ? 0 : -1}
                  type="button"
                >
                  {section.label}
                </button>
              ))}
            </div>
            {phase.error ? <div className="inspector-error">{phase.error}</div> : null}
            <div
              aria-label={sections.find((section) => section.id === phase.section)?.label}
              aria-labelledby={`run-inspector-tab-${phase.section}`}
              className="run-detail__scroll"
              id={`run-inspector-panel-${phase.section}`}
              role="tabpanel"
            >
              {phase.isLoadingTask && !phase.taskDetail ? (
                <InspectorState loading message="正在加载任务基础详情…" />
              ) : phase.section === "detail" ? (
                <TaskDetailSection phase={phase} onStartWithoutTerminal={() => void startWithoutTerminal(port)} />
              ) : phase.section === "process" ? (
                <TaskProcessSection phase={phase} />
              ) : phase.section === "capabilities" ? (
                <TaskCapabilitiesSection phase={phase} />
              ) : (
                <TaskRunSection phase={phase} onLoadOlder={() => void loadOlder(port)} />
              )}
              {phase.section === "detail" ? (
                <InspectorRecoveryActions
                  phase={phase}
                  onInstruction={setRetryInstruction}
                  onRestart={() => void restart(port)}
                  onRetry={() => void retry(port)}
                />
              ) : null}
            </div>
          </div>
        </div>
      </section>
    </div>
  );
}
