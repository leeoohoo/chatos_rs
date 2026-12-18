import { useState } from "react";
import type { OpenInspectorPhase } from "../application/runInspectorStore";

export function InspectorHeaderActions({
  phase,
  onCancel,
}: {
  phase: OpenInspectorPhase;
  onCancel(): void;
}) {
  const [confirming, setConfirming] = useState<string | null>(null);
  const task = phase.taskDetail?.task;
  if (!task?.canCancel) return null;
  const key = JSON.stringify([task.taskId, task.version]);
  return confirming === key ? (
    <div className="inspector-confirm">
      <span>确定停止这个任务？</span>
      <button disabled={phase.action != null} onClick={() => setConfirming(null)} type="button">返回</button>
      <button
        className="inspector-danger-button"
        disabled={phase.action != null}
        onClick={() => { setConfirming(null); onCancel(); }}
        type="button"
      >
        {phase.action === "cancel" ? "正在停止…" : "停止"}
      </button>
    </div>
  ) : (
    <button
      className="inspector-stop-button"
      disabled={phase.action != null}
      onClick={() => setConfirming(key)}
      type="button"
    >
      ◼ 停止
    </button>
  );
}

export function InspectorRecoveryActions({
  phase,
  onInstruction,
  onRetry,
  onRestart,
}: {
  phase: OpenInspectorPhase;
  onInstruction(value: string): void;
  onRetry(): void;
  onRestart(): void;
}) {
  const [confirming, setConfirming] = useState<string | null>(null);
  const detail = phase.taskDetail;
  if (!detail) return null;
  const { task } = detail;
  if (!task.canRetry) return null;
  const key = JSON.stringify([task.taskId, task.version, task.lastRunId]);
  const busy = phase.action != null;
  return (
    <section className="inspector-recovery">
      <div>
        <strong>重新运行任务</strong>
        <p>可以补充重试说明，也可以留空直接运行。</p>
      </div>
      <textarea
        aria-label="重试说明"
        disabled={busy}
        maxLength={8_000}
        onChange={(event) => onInstruction(event.target.value)}
        placeholder="例如：使用当前日期重新查询，并汇总已确认的信息"
        value={phase.retryInstruction}
      />
      <button className="primary-button inspector-action-button" disabled={busy} onClick={onRetry} type="button">
        {phase.action === "retry" ? "正在提交…" : "重新运行"}
      </button>
      {task.canForceRestart && (confirming === key ? (
        <div className="inspector-confirm">
          <span>执行曾意外中断。请确认已检查上次操作的结果，避免重复执行。</span>
          <button disabled={busy} onClick={() => setConfirming(null)} type="button">返回</button>
          <button disabled={busy} onClick={() => { setConfirming(null); onRestart(); }} type="button">
            确认恢复
          </button>
        </div>
      ) : (
        <button disabled={busy} onClick={() => setConfirming(key)} type="button">恢复中断的任务</button>
      ))}
    </section>
  );
}
