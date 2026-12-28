import { RequirementButton } from "../../requirement-surveys/ui/RequirementButton";
import type { OpenInspectorPhase } from "../application/runInspectorStore";
import { SafeMarkdownPreview } from "../../notepad/ui/SafeMarkdownPreview";
import {
  isTaskExecutionActive,
  taskExecutionPendingMessage,
} from "../domain/runInspector";

const acceptanceLabel = {
  pending: "待校验",
  in_progress: "校验中",
  passed: "已通过",
  failed: "未通过",
  not_verified: "未核验",
  blocked: "阻塞",
  not_applicable: "不适用",
};

export function TaskDetailSection({ phase, onStartWithoutTerminal }: {
  phase: OpenInspectorPhase;
  onStartWithoutTerminal(): void;
}) {
  const detail = phase.taskDetail;
  if (!detail) return <InspectorState loading={phase.isLoadingTask} message="正在加载任务详情…" />;
  const { task, run } = detail;
  const executionActive = isTaskExecutionActive(task.status);
  const blocker = task.writeLockBlocker;
  return (
    <div className="inspector-section">
      <RequirementButton scope={{ source_task_id: task.taskId }} />
      {task.frozenPlan && <InfoCard title={"引用方案 · 第 " + task.frozenPlan.revision + " 版"}>
        <details><summary>{task.frozenPlan.title}</summary><SafeMarkdownPreview markdown={task.frozenPlan.markdown} /></details>
        <RequirementButton scope={{ survey_id: task.frozenPlan.source_survey_id }} />
      </InfoCard>}
      <InfoCard title="任务目标">
        <TextValue value={task.objective ?? task.description} fallback="这个任务没有额外目标说明。" />
      </InfoCard>
      {task.description && task.description !== task.objective ? (
        <InfoCard title="说明"><TextValue value={task.description} /></InfoCard>
      ) : null}
      {task.acceptance?.checks.length ? (
        <InfoCard title="验收项目">
          <p className="inspector-text">{task.acceptance.passed} / {task.acceptance.applicable} 已通过</p>
          {task.acceptance.checks.map((check) => (
            <div className="inspector-definition" key={check.criterion_index}>
              <span>{acceptanceLabel[check.status]}</span>
              <div>
                <strong>{check.criterion_index + 1}. {check.criterion}</strong>
                {check.evidence.trim() ? <TextValue value={check.evidence} /> : null}
              </div>
            </div>
          ))}
        </InfoCard>
      ) : null}
      {blocker ? (
        <InfoCard tone="attention" title="等待项目写锁">
          <p>占用任务：{blocker.title.trim() || blocker.task_id}{blocker.paused ? "（已暂停）" : ""}</p>
          {blocker.can_start_without_terminal ? (
            <>
              <p>移除此任务的终端权限后继续运行。</p>
              <button className="primary-button inspector-action-button" type="button"
                disabled={phase.action != null} onClick={onStartWithoutTerminal}>
                {phase.action === "startWithoutTerminal" ? "正在提交…" : "无终端运行"}
              </button>
            </>
          ) : null}
        </InfoCard>
      ) : executionActive ? (
        <InfoCard tone="attention" title={statusLabel(task.status)}>
          <TextValue value={taskExecutionPendingMessage(task.status)} />
        </InfoCard>
      ) : null}
      {!executionActive && run?.reportContent ? (
        <InfoCard title="模型输出"><TextValue value={run.reportContent} /></InfoCard>
      ) : null}
      {!executionActive && task.resultSummary && task.resultSummary.trim() !== run?.reportContent?.trim() ? (
        <InfoCard title="结果摘要"><TextValue value={task.resultSummary} /></InfoCard>
      ) : null}
      <InfoCard title="任务信息">
        <Definition label="状态" value={statusLabel(task.presentationStatus)} />
        <Definition label="模型配置" value={task.modelConfigRef} mono />
        {task.thinkingLevel ? <Definition label="推理级别" value={task.thinkingLevel} /> : null}
        <Definition label="任务 ID" value={task.taskId} mono />
        <Definition label="创建时间" value={formatDateTime(task.createdAtUnixMs)} />
        <Definition label="更新时间" value={formatDateTime(task.updatedAtUnixMs)} />
      </InfoCard>
      {run?.errorMessage ? (
        <InfoCard tone="error" title="错误"><TextValue value={run.errorMessage} /></InfoCard>
      ) : null}
    </div>
  );
}

export function TaskProcessSection({ phase }: { phase: OpenInspectorPhase }) {
  const detail = phase.taskDetail;
  if (!detail) return <InspectorState loading={phase.isLoadingTask} message="正在加载执行过程…" />;
  if (detail.task.processEntries.length === 0) {
    return <InspectorState message="该任务还没有记录执行过程。" />;
  }
  return (
    <div className="process-timeline">
      {detail.task.processEntries.map((entry) => (
        <article className="process-entry" key={entry.id}>
          <span className="process-entry__marker" />
          <div>
            {entry.kind !== "replace" ? (
              <header>
                {entry.heading ? <strong>{entry.heading}</strong> : null}
                <time>{formatDateTime(entry.createdAtUnixMs)}</time>
              </header>
            ) : null}
            <div className="inspector-markdown"><SafeMarkdownPreview markdown={entry.content} /></div>
          </div>
        </article>
      ))}
    </div>
  );
}

export function TaskCapabilitiesSection({ phase }: { phase: OpenInspectorPhase }) {
  const usage = phase.taskDetail?.task.capabilityUsage;
  if (!phase.taskDetail) return <InspectorState loading={phase.isLoadingTask} message="正在加载插件与工具记录…" />;
  if (!usage) return <InspectorState message="任务产生真实调用后，会在这里集中展示。" />;
  const totalCalls = usage.tools.reduce((sum, tool) => sum + tool.call_count, 0);
  const usedPlugins = usage.plugins.filter((plugin) => plugin.call_count > 0);
  return (
    <div className="inspector-section capability-usage">
      <InfoCard title="插件与工具">
        <p className="inspector-text">只在这里汇总本任务真实使用的能力</p>
        <div className="capability-facts">
          <Definition label="调用次数" value={`${totalCalls} 次`} />
          <Definition label="实际插件" value={`${usedPlugins.length}`} />
          <Definition label="工具种类" value={`${usage.tools.length}`} />
        </div>
      </InfoCard>
      <InfoCard title="实际使用的插件">
        {usedPlugins.length > 0 ? usedPlugins.map((plugin) => (
          <div className="capability-row" key={plugin.id}>
            <strong>{plugin.display_name}</strong><span>{plugin.call_count} 次</span>
          </div>
        )) : <p className="inspector-text">本任务没有调用插件能力。</p>}
      </InfoCard>
      <InfoCard title="插件与外部工具调用">
        {usage.tools.length > 0 ? usage.tools.map((tool) => (
          <div className="capability-row" key={`${tool.plugin_id ?? "builtin"}:${tool.display_name}:${tool.status}`}>
            <div><strong>{tool.display_name}</strong><small>{tool.plugin_name ? `插件 · ${tool.plugin_name}` : routeLabel(tool.route)}</small></div>
            <span>{tool.status} · {tool.call_count} 次</span>
          </div>
        )) : <p className="inspector-text">尚未产生插件或外部工具调用。</p>}
      </InfoCard>
    </div>
  );
}

function routeLabel(route: string) {
  switch (route.toLowerCase()) {
    case "external_mcp": case "mcp": return "外部 MCP 工具";
    case "plugin": case "capability": return "插件能力";
    case "project": return "项目工具";
    default: return "系统内置工具";
  }
}

export function TaskRunSection({
  phase,
  onLoadOlder,
}: {
  phase: OpenInspectorPhase;
  onLoadOlder(): void;
}) {
  if (phase.isLoadingSection && !phase.runDetail) {
    return <InspectorState loading message="正在加载最新运行详情…" />;
  }
  const detail = phase.runDetail;
  if (!detail) {
    return <InspectorState message={phase.taskDetail?.task.lastRunId ? "运行详情暂时不可用。" : "该任务还没有 Run。"} />;
  }
  return (
    <div className="inspector-section">
      {detail.run.reportContent ? (
        <InfoCard title="模型输出"><TextValue value={detail.run.reportContent} /></InfoCard>
      ) : null}
      {detail.run.resultSummary
        && detail.run.resultSummary.trim() !== detail.run.reportContent?.trim() ? (
          <InfoCard title="运行结果摘要"><TextValue value={detail.run.resultSummary} /></InfoCard>
        ) : null}
      <InfoCard title="运行信息">
        <Definition label="状态" value={statusLabel(detail.run.status)} />
        <Definition label="迭代" value={`${detail.run.iteration} / ${detail.run.maxIterations}`} />
        <Definition label="Run ID" value={detail.run.runId} mono />
        <Definition label="开始时间" value={formatDateTime(detail.run.createdAtUnixMs)} />
        {detail.run.finishedAtUnixMs != null ? (
          <Definition label="结束时间" value={formatDateTime(detail.run.finishedAtUnixMs)} />
        ) : null}
      </InfoCard>
      {detail.run.errorMessage ? (
        <InfoCard tone="error" title="错误"><TextValue value={detail.run.errorMessage} /></InfoCard>
      ) : null}
      <section className="run-events-card">
        <h4>运行事件</h4>
        {detail.events.length > 0 ? (
          <div className="run-event-list">
            {detail.events.map((event) => (
              <article className="run-event" key={event.eventId}>
                <span className="run-event__dot" />
                <div>
                  <div className="run-event__title">
                    <strong>{eventTitle(event.eventType)}</strong>
                    <time>{formatTime(event.createdAtUnixMs)}</time>
                  </div>
                  {event.summary ? <p>{event.summary}</p> : null}
                  {event.status ? <small>{event.status}</small> : null}
                </div>
              </article>
            ))}
            {detail.eventsHasMore ? (
              <button
                className="history-more"
                disabled={phase.isLoadingOlder || phase.isLoadingSection || phase.action != null}
                onClick={onLoadOlder}
                type="button"
              >
                {phase.isLoadingOlder ? "正在加载…" : "加载更早的运行事件"}
              </button>
            ) : null}
          </div>
        ) : <p className="run-events-empty">该次运行尚未写入诊断事件。</p>}
      </section>
    </div>
  );
}

export function InspectorState({
  loading = false,
  message,
}: {
  loading?: boolean;
  message: string;
}) {
  return (
    <div className="run-detail__state">
      {loading ? <span className="spinner" /> : <span className="empty-symbol">◇</span>}
      <span>{message}</span>
    </div>
  );
}

function InfoCard({
  title,
  tone,
  children,
}: {
  title: string;
  tone?: "attention" | "error";
  children: React.ReactNode;
}) {
  return (
    <section className={tone ? `inspector-card inspector-card--${tone}` : "inspector-card"}>
      <h4>{title}</h4>
      {children}
    </section>
  );
}

function Definition({ label, value, mono = false }: { label: string; value: string; mono?: boolean }) {
  return (
    <div className="inspector-definition">
      <span>{label}</span>
      <strong className={mono ? "inspector-mono" : undefined}>{value}</strong>
    </div>
  );
}

function TextValue({ value, fallback }: { value: string | null; fallback?: string }) {
  return <div className="inspector-markdown"><SafeMarkdownPreview markdown={value?.trim() || fallback || "—"} /></div>;
}

export function statusLabel(status: string) {
  const labels: Record<string, string> = {
    pending: "等待调度",
    ready: "准备执行",
    queued: "排队中",
    running: "执行中",
    model_ready: "模型准备中",
    model_running: "模型执行中",
    waiting_tool_result: "等待工具",
    continuation_ready: "准备继续",
    waiting_user: "等待用户",
    retry_scheduled: "等待重试",
    paused: "已暂停",
    needs_review: "需要处理",
    reviewing_followup: "审查追加要求",
    waiting_confirmation: "等待确认",
    succeeded: "已完成",
    failed: "任务未完成",
    blocked: "已阻塞",
    waiting_project_lock: "等待项目写锁",
    dependency_delivery_blocked: "前置任务交付阻塞 · 未启动",
    dependency_blocked: "前置任务未满足 · 未启动",
    result_blocked: "执行结束 · 交付阻塞",
    execution_failed: "执行失败",
    evidence_incomplete: "部分完成 · 待核验",
    acceptance_failed: "未通过验收",
    acceptance_passed: "验收通过",
    cancelled: "已取消",
  };
  return labels[status.trim().toLowerCase()] ?? status;
}

function eventTitle(value: string) {
  return value
    .replaceAll("_", " ")
    .replaceAll(".", " · ")
    .replace(/\b\w/g, (character) => character.toUpperCase());
}

function formatTime(unixMilliseconds: number) {
  return new Intl.DateTimeFormat("zh-CN", {
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  }).format(new Date(unixMilliseconds));
}

function formatDateTime(unixMilliseconds: number) {
  return new Intl.DateTimeFormat("zh-CN", {
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  }).format(new Date(unixMilliseconds));
}
