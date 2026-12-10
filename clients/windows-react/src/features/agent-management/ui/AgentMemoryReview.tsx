import { useEffect, useId, useRef, useState } from "react";
import {
  memoryReviewScopes,
  type AgentMemoryReviewAction,
  type AgentMemoryReviewMutation,
  type AgentMemoryReviewObservation,
  type AgentMemoryReviewScope,
  type AgentMemoryReviewTarget,
} from "../domain/agentMemoryReview";
import type { AgentManagementPort } from "../ports/AgentManagementPort";

const scopeLabels: Record<AgentMemoryReviewScope, string> = {
  thread: "当前会话",
  project: "当前项目",
  agent: "Agent 经验",
};

type ReviewPort = NonNullable<AgentManagementPort["reviewMemory"]>;

export function AgentMemoryReviewButton({ ownerUserId, target, review }: {
  ownerUserId: string;
  target: AgentMemoryReviewTarget;
  review: ReviewPort;
}) {
  const [open, setOpen] = useState(false);
  return <>
    <button className="agent-memory-review-trigger" onClick={() => setOpen(true)} type="button">记忆</button>
    {open && <AgentMemoryReviewDialog
      ownerUserId={ownerUserId} target={target} review={review} onClose={() => setOpen(false)}
    />}
  </>;
}

function AgentMemoryReviewDialog({ ownerUserId, target, review, onClose }: {
  ownerUserId: string;
  target: AgentMemoryReviewTarget;
  review: ReviewPort;
  onClose(): void;
}) {
  const dialog = useRef<HTMLDialogElement | null>(null);
  const heading = useId();
  const [scope, setScope] = useState<AgentMemoryReviewScope>(target.kind === "team" ? "project" : "thread");
  const [items, setItems] = useState<AgentMemoryReviewObservation[]>([]);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string>();
  const [refreshRevision, refresh] = useState(0);
  const [correction, setCorrection] = useState<{ fact: AgentMemoryReviewObservation; text: string }>();
  const [forgetting, setForgetting] = useState<AgentMemoryReviewObservation>();
  const [retry, setRetry] = useState<AgentMemoryReviewMutation>();
  const targetKind = target.kind;
  const targetId = target.kind === "direct" ? target.room_id : target.team_id;
  const agent = target.kind === "team" ? target.agent_id : "";

  useEffect(() => {
    dialog.current?.showModal();
  }, []);

  useEffect(() => {
    let current = true;
    setLoading(true);
    setError(undefined);
    setItems([]);
    const boundTarget: AgentMemoryReviewTarget = targetKind === "direct"
      ? { kind: "direct", room_id: targetId }
      : { kind: "team", team_id: targetId, agent_id: agent };
    void review({ ownerUserId, target: boundTarget, scope }).then((observations) => {
      if (current) setItems(observations ?? []);
    }).catch((failure: unknown) => {
      if (current) setError(failure instanceof Error ? failure.message : String(failure));
    }).finally(() => {
      if (current) setLoading(false);
    });
    return () => { current = false; };
  }, [ownerUserId, targetKind, targetId, agent, review, scope, refreshRevision]);

  async function submit(mutation: AgentMemoryReviewMutation) {
    setSaving(true);
    setError(undefined);
    try {
      await review({ ownerUserId, target, scope, mutation });
      setRetry(undefined);
      setCorrection(undefined);
      setForgetting(undefined);
      refresh((revision) => revision + 1);
    } catch (failure) {
      setRetry(mutation);
      setError(failure instanceof Error ? failure.message : String(failure));
    } finally {
      setSaving(false);
    }
  }

  function change(fact: AgentMemoryReviewObservation, action: AgentMemoryReviewAction) {
    void submit({ factId: fact.factId, revision: fact.revision, operationId: crypto.randomUUID(), action });
  }

  return <dialog
    aria-labelledby={heading}
    className="agent-editor agent-memory-review"
    onCancel={(event) => { event.preventDefault(); if (!saving) onClose(); }}
    ref={dialog}
  >
    <header><h2 id={heading}>记忆</h2><button aria-label="关闭记忆" disabled={saving} onClick={onClose} type="button">×</button></header>
    <div className="agent-editor__body">
      <label>范围<select disabled={saving} value={scope} onChange={(event) => {
        const next = memoryReviewScopes.find((value) => value === event.target.value);
        if (!next) return;
        setCorrection(undefined);
        setForgetting(undefined);
        setRetry(undefined);
        setItems([]);
        setLoading(true);
        setScope(next);
      }}>
        {memoryReviewScopes.filter((value) => value !== "project" || target.kind === "team")
          .map((value) => <option key={value} value={value}>{scopeLabels[value]}</option>)}
      </select></label>
      {error && <div className="agent-editor__error" role="alert">{error}
        {retry && <button disabled={saving} onClick={() => void submit(retry)} type="button">重试操作</button>}
        <button disabled={saving || loading} onClick={() => { setRetry(undefined); refresh((value) => value + 1); }} type="button">重新读取</button>
      </div>}
      {loading && <p role="status">正在读取记忆…</p>}
      {!loading && !error && items.length === 0 && <p>此范围暂无记忆。</p>}
      {items.map((item) => <article className="agent-memory-review__fact" key={item.factId}>
        <strong>{item.factKey}</strong>
        <p>{typeof item.value === "string" ? item.value : JSON.stringify(item.value)}</p>
        <small>{[
          item.state === "superseded" && "已更新",
          item.state === "uncertain" && "待确认",
          item.conflictsWith.length > 0 && "有冲突",
          item.corrected && "已更正",
          item.pinned && "已固定",
          item.deprioritized && "已降低优先级",
          item.observedAt,
        ].filter(Boolean).join(" · ")}</small>
        {item.sourceRefs.length > 0 && <details><summary>证据</summary>
          <ul>{item.sourceRefs.map((id) => <li key={id}><code>{id}</code></li>)}</ul>
        </details>}
        <div className="agent-memory-review__actions">
          <button disabled={saving} onClick={() => setCorrection({ fact: item, text: typeof item.value === "string" ? item.value : "" })} type="button">更正</button>
          <button disabled={saving} onClick={() => change(item, { kind: item.pinned ? "unpin" : "pin" })} type="button">{item.pinned ? "取消固定" : "固定"}</button>
          {item.corrected && <button disabled={saving} onClick={() => change(item, { kind: "clear_correction" })} type="button">撤销更正</button>}
          <button disabled={saving} onClick={() => change(item, { kind: item.deprioritized ? "restore_priority" : "deprioritize" })} type="button">{item.deprioritized ? "恢复优先级" : "降低优先级"}</button>
          <button disabled={saving} onClick={() => setForgetting(item)} type="button">遗忘</button>
        </div>
        {correction?.fact.factId === item.factId && <div>
          <label>更正内容<textarea maxLength={2000} value={correction.text} onChange={(event) => setCorrection({ fact: item, text: event.target.value })} /></label>
          <button disabled={saving || !correction.text.trim()} onClick={() => change(item, { kind: "correct", replacement: correction.text.trim() })} type="button">保存更正</button>
          <button disabled={saving} onClick={() => setCorrection(undefined)} type="button">取消</button>
        </div>}
        {forgetting?.factId === item.factId && <div>
          <p>这条事实及支持它的证据将退出记忆召回，原始会话仍可在历史记录中查看。</p>
          <button disabled={saving} onClick={() => change(item, { kind: "forget" })} type="button">确认遗忘</button>
          <button disabled={saving} onClick={() => setForgetting(undefined)} type="button">取消</button>
        </div>}
      </article>)}
    </div>
  </dialog>;
}
