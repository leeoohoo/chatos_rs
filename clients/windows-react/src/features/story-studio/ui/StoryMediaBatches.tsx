import { useCallback, useEffect, useRef, useState } from "react";
import type {
  StoryMediaBatchKind,
  StoryMediaBatchPreparation,
  StoryMediaBatchSnapshot,
  StoryProject,
} from "../domain/storyStudio";
import { useStoryStudioStore } from "../application/storyStudioStore";
import type { StoryStudioPort } from "../ports/StoryStudioPort";
import { EMPTY_STORY_BATCHES } from "./StoryDisplay";

export function StoryMediaBatchPreviewSheet({ port, project, onClose }: {
  port: StoryStudioPort;
  project: StoryProject;
  onClose(): void;
}) {
  const ownerUserId = useStoryStudioStore((state) => state.ownerUserId);
  const presentationId = useStoryStudioStore((state) => state.presentationId);
  const busy = useStoryStudioStore((state) => state.busy);
  const startMediaBatch = useStoryStudioStore((state) => state.startMediaBatch);
  const [kind, setKind] = useState<StoryMediaBatchKind>("pipeline");
  const [eligible, setEligible] = useState<string[]>([]);
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [preview, setPreview] = useState<StoryMediaBatchPreparation | null>(null);
  const [userIdeas, setUserIdeas] = useState("");
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const requestSequence = useRef(0);

  const requestPreview = useCallback(async (
    nextKind: StoryMediaBatchKind,
    targetIds?: string[],
  ) => {
    if (!ownerUserId || !presentationId || !project.baseFingerprint) return;
    if (targetIds?.length === 0) {
      requestSequence.current += 1;
      setSelected(new Set());
      setPreview(null);
      setError(null);
      setLoading(false);
      return;
    }
    const sequence = ++requestSequence.current;
    setLoading(true);
    setError(null);
    try {
      const value = await port.previewMediaBatch({
        ownerUserId,
        presentationId,
        projectId: project.id,
        baseFingerprint: project.baseFingerprint,
        kind: nextKind,
        targetIds,
        userIdeas,
      });
      if (requestSequence.current !== sequence) return;
      setEligible(value.eligibleTargetIds);
      setSelected(new Set(value.preparation?.requestedTargetIds ?? targetIds ?? value.eligibleTargetIds));
      setPreview(value.preparation);
      setLoading(false);
      setError(value.validationError);
    } catch (reason) {
      if (requestSequence.current !== sequence) return;
      setPreview(null);
      setLoading(false);
      setError(storyViewErrorMessage(reason, "批量制作计划暂时无法预览。"));
    }
  }, [ownerUserId, port, presentationId, project.baseFingerprint, project.id, userIdeas]);

  useEffect(() => {
    setEligible([]);
    setSelected(new Set());
    setPreview(null);
    void requestPreview(kind);
  }, [kind, requestPreview]);

  const choose = (targetId: string, checked: boolean) => {
    const next = new Set(selected);
    if (checked) next.add(targetId);
    else next.delete(targetId);
    setSelected(next);
    void requestPreview(kind, eligible.filter((id) => next.has(id)));
  };
  const resources = [...project.characters, ...project.scenes, ...project.props];
  const counts = preview?.steps.reduce<Record<string, number>>((result, step) => {
    result[step.kind] = (result[step.kind] ?? 0) + 1;
    return result;
  }, {}) ?? {};
  const videoSeconds = preview?.steps
    .filter((step) => step.kind === "videos")
    .reduce((total, step) => total + (project.segments.find((item) => item.id === step.targetId)?.seconds ?? 0), 0) ?? 0;
  const start = async () => {
    if (!preview) return;
    if (await startMediaBatch(port, preview, userIdeas)) onClose();
  };

  return (
    <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) onClose(); }}>
      <section aria-label="按已保存描述批量制作" aria-modal="true" className="story-sheet story-batch-sheet" role="dialog">
        <header><div><span>▦</span><div><h2>按已保存描述批量制作</h2><p>预览由原生层按 macOS 的同一套规则生成；此步骤不会提交 AI 任务。</p></div></div><button aria-label="关闭" onClick={onClose} type="button">×</button></header>
        <div className="story-batch-sheet__body">
          <div className="story-batch-kinds" role="tablist" aria-label="批量制作环节">
            {BATCH_KINDS.map((item) => <button aria-selected={kind === item.id} className={kind === item.id ? "is-selected" : ""} key={item.id} onClick={() => setKind(item.id)} role="tab" type="button">{item.label}</button>)}
          </div>
          <label>统一补充要求<textarea maxLength={2_000} onChange={(event) => setUserIdeas(event.target.value)} placeholder="例如：整体更温暖、减少快速运镜，或突出某个角色" value={userIdeas} /></label>
          <div className="story-batch-target-heading"><span>只列出当前可执行、尚未完成的目标</span><div><button disabled={eligible.length === 0} onClick={() => void requestPreview(kind, eligible)} type="button">全选</button><button disabled={selected.size === 0} onClick={() => void requestPreview(kind, [])} type="button">清空</button></div></div>
          <div className="story-batch-targets">
            {loading && eligible.length === 0 ? <div className="story-studio__loading"><span className="mini-spinner" />正在核对可执行目标…</div> : eligible.length === 0 ? <p>没有就绪目标，请先完成文字计划或确认参考图片。</p> : eligible.map((targetId) => {
              const target = batchCandidate(project, kind, targetId);
              return <label key={targetId}><input checked={selected.has(targetId)} disabled={loading} onChange={(event) => choose(targetId, event.target.checked)} type="checkbox" /><span><strong>{target.name}</strong><small>{target.detail}</small></span></label>;
            })}
          </div>
          {kind === "pipeline" && <p className="story-batch-note">执行顺序：缺少的关联素材 → 每段首帧 → 需要的尾帧 → 所选视频。已有确认版本保持不变；已有未确认图片必须先由你选定。</p>}
          {preview && <section className="story-batch-summary"><header><strong>原生执行计划已验证</strong><span>{preview.executionMode === "directVideos" ? "独立顺序视频队列" : "可恢复持久化批次"}</span></header><div><span><strong>{preview.requestedTargetIds.length}</strong>目标</span><span><strong>{counts.assets ?? 0}</strong>素材图</span><span><strong>{(counts.frames ?? 0) + (counts.lastFrames ?? 0)}</strong>首尾帧</span><span><strong>{counts.videos ?? 0}</strong>视频</span><span><strong>{videoSeconds}</strong>视频秒数</span></div><ol>{preview.steps.map((step, index) => <li key={step.id}><span>{index + 1}</span>{batchStepLabel(step.kind)} · {batchTargetName(project, step.targetId)}</li>)}</ol></section>}
          {error && <p className="story-batch-error" role="alert">{error}</p>}
        </div>
        <footer><small>{preview?.executionMode === "directVideos" ? "分段视频必须进入独立顺序队列，不会混入持久化图片批次。" : "创建后会持久化为可恢复队列；本步骤只登记计划，不会伪造完成状态。"}</small><div><button onClick={onClose} type="button">取消</button>{preview && <button className="story-primary-button" disabled={busy || loading} onClick={() => void start()} type="button">{busy ? (preview.executionMode === "directVideos" ? "正在顺序生成…" : "正在创建队列…") : (preview.executionMode === "directVideos" ? "确认并顺序生成" : "确认并创建队列")}</button>}</div></footer>
      </section>
    </div>
  );
}

export function StoryMediaBatchPanel({ port, projectId }: { port: StoryStudioPort; projectId: string }) {
  const storedBatches = useStoryStudioStore((state) => state.mediaBatches[projectId]);
  const batches = storedBatches ?? EMPTY_STORY_BATCHES;
  const unreadable = useStoryStudioStore((state) => state.mediaBatchHistoryUnreadable[projectId] ?? 0);
  const nextCursor = useStoryStudioStore((state) => state.mediaBatchHistoryNextCursor[projectId] ?? null);
  const busy = useStoryStudioStore((state) => state.busy);
  const abandon = useStoryStudioStore((state) => state.abandonMediaBatch);
  const resume = useStoryStudioStore((state) => state.resumeMediaBatch);
  const loadMore = useStoryStudioStore((state) => state.loadMoreMediaBatchHistory);
  const [showHistory, setShowHistory] = useState(false);
  const [loadingMore, setLoadingMore] = useState(false);
  const [confirmAbandon, setConfirmAbandon] = useState<StoryMediaBatchSnapshot | null>(null);
  const latest = batches[0];
  if (!latest && unreadable === 0) return null;
  const complete = latest?.steps.filter((step) => step.completed).length ?? 0;
  const unfinished = latest && !["completed", "abandoned"].includes(latest.status);
  const requestMore = async () => {
    setLoadingMore(true);
    await loadMore(port, projectId);
    setLoadingMore(false);
  };
  return <>
    <section className="story-batch-panel">
      <span aria-hidden="true">{latest?.status === "completed" ? "✓" : "▦"}</span>
      <div>
        <header><strong>制作队列</strong>{latest && <small>{batchStatusLabel(latest.status)}</small>}</header>
        {latest ? <><progress max={Math.max(latest.steps.length, 1)} value={complete} /><p>已完成 {complete} / {latest.steps.length} 个步骤 · {batchKindLabel(latest.kind)}</p>{latest.error && <em>{latest.error}</em>}{latest.events.length > 0 && <ol className="story-batch-events">{latest.events.slice(-3).reverse().map((event) => <li key={event.id}>{event.detail}</li>)}</ol>}</> : <p>没有可读取的制作记录。</p>}
        {unreadable > 0 && <em>{unreadable} 条损坏记录已隔离</em>}
      </div>
      <div className="story-batch-actions">
        <button onClick={() => setShowHistory(true)} type="button">查看历史</button>
        {unfinished && <button disabled={busy} onClick={() => void resume(port, projectId, latest.id)} type="button">{busy && latest.status === "running" ? "执行中…" : "恢复批次"}</button>}
        {unfinished && <button className="story-danger-button" disabled={busy} onClick={() => setConfirmAbandon(latest)} type="button">核对后结束</button>}
      </div>
    </section>
    {showHistory && <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) setShowHistory(false); }}>
      <section aria-label="制作历史" aria-modal="true" className="story-sheet story-batch-history-sheet" role="dialog">
        <header><div><span>▦</span><div><h2>制作历史</h2><p>查看每个原生批次的检查点、最近事件与恢复状态。</p></div></div><button aria-label="关闭" onClick={() => setShowHistory(false)} type="button">×</button></header>
        <div className="story-batch-history-list">
          {batches.map((batch) => {
            const completed = batch.steps.filter((step) => step.completed).length;
            const canContinue = !["completed", "abandoned"].includes(batch.status);
            return <article key={batch.id}>
              <header><div><strong>{batchKindLabel(batch.kind)}</strong><small>{new Date(batch.consentAtUnixMs).toLocaleString()}</small></div><span>{batchStatusLabel(batch.status)}</span></header>
              <progress max={Math.max(batch.steps.length, 1)} value={completed} />
              <p>已完成 {completed} / {batch.steps.length} 个步骤</p>
              {batch.error && <em>{batch.error}</em>}
              <ol>{batch.events.slice(-50).reverse().map((event) => <li key={event.id}><time>{new Date(event.dateUnixMs).toLocaleTimeString()}</time><span>{event.detail}</span></li>)}</ol>
              {canContinue && <footer><button disabled={busy} onClick={() => void resume(port, projectId, batch.id)} type="button">恢复批次</button><button className="story-danger-button" disabled={busy} onClick={() => setConfirmAbandon(batch)} type="button">核对后结束</button></footer>}
            </article>;
          })}
          {unreadable > 0 && <p className="story-batch-history-warning">{unreadable} 条损坏记录已安全隔离，未用于恢复。</p>}
        </div>
        <footer><button disabled={!nextCursor || loadingMore} onClick={() => void requestMore()} type="button">{loadingMore ? "正在读取…" : nextCursor ? "加载更早记录" : "没有更早记录"}</button><button onClick={() => setShowHistory(false)} type="button">完成</button></footer>
      </section>
    </div>}
    {confirmAbandon && <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) setConfirmAbandon(null); }}><section aria-label="确认结束旧批次" aria-modal="true" className="story-sheet" role="dialog"><header><div><span>!</span><div><h2>已核实原生成任务？</h2><p>结束旧批次前必须核对服务商记录，避免重复提交和重复计费。</p></div></div><button aria-label="关闭" onClick={() => setConfirmAbandon(null)} type="button">×</button></header><div className="story-sheet__body"><p className="story-retry-warning">已有图片、视频和任务记录会保留。图片提交结果不明时，请先确认失败或未创建；结束后重新生成可能再次计费。</p></div><footer><button onClick={() => setConfirmAbandon(null)} type="button">取消</button><button className="story-retry-confirm" disabled={busy} onClick={() => { const batch = confirmAbandon; setConfirmAbandon(null); void abandon(port, projectId, batch.id); }} type="button">已核对，结束旧批次</button></footer></section></div>}
  </>;
}

function batchStatusLabel(status: ReturnType<typeof useStoryStudioStore.getState>["mediaBatches"][string][number]["status"]) {
  if (status === "completed") return "已完成";
  if (status === "abandoned") return "已结束";
  if (status === "needsReview") return "需要核对";
  if (status === "running") return "执行中";
  if (status === "ready") return "已创建";
  return "已暂停";
}

function batchKindLabel(kind: Exclude<StoryMediaBatchKind, "videos">) {
  if (kind === "assets") return "素材图片";
  if (kind === "frames") return "分段首帧";
  if (kind === "lastFrames") return "分段尾帧";
  return "一键全流程";
}

const BATCH_KINDS: { id: StoryMediaBatchKind; label: string }[] = [
  { id: "pipeline", label: "一键全流程" },
  { id: "assets", label: "素材图片" },
  { id: "frames", label: "分段首帧" },
  { id: "lastFrames", label: "分段尾帧" },
  { id: "videos", label: "分段视频" },
];

function batchStepLabel(kind: Exclude<StoryMediaBatchKind, "pipeline">) {
  if (kind === "assets") return "素材图片";
  if (kind === "frames") return "分段首帧";
  if (kind === "lastFrames") return "分段尾帧";
  return "分段视频";
}

function batchTargetName(project: StoryProject, targetId: string) {
  return [...project.characters, ...project.scenes, ...project.props]
    .find((item) => item.id === targetId)?.name
    ?? project.segments.find((item) => item.id === targetId)?.title
    ?? targetId;
}

function batchCandidate(project: StoryProject, kind: StoryMediaBatchKind, targetId: string) {
  if (kind === "assets") {
    const resource = [...project.characters, ...project.scenes, ...project.props]
      .find((item) => item.id === targetId);
    return {
      name: resource?.name ?? targetId,
      detail: resource?.imagePrompt || "已保存的素材描述",
    };
  }
  const segment = project.segments.find((item) => item.id === targetId);
  return {
    name: segment?.title ?? targetId,
    detail: segment?.synopsis || "已保存的分段描述",
  };
}

function storyViewErrorMessage(error: unknown, fallback: string) {
  return error instanceof Error && error.message.trim() ? error.message : fallback;
}
