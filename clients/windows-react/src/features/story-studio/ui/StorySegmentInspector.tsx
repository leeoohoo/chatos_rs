import { useEffect, useState } from "react";
import type { MediaStudioPort } from "../../media-studio/ports/MediaStudioPort";
import { isStorySegmentReady, storyConfirmedImage } from "../domain/storyStudio";
import type { StoryProject } from "../domain/storyStudio";
import { useStoryStudioStore } from "../application/storyStudioStore";
import type {
  StoryImageImportTarget,
  StorySegmentEditDraft,
  StorySegmentRelationEdit,
  StoryStudioPort,
} from "../ports/StoryStudioPort";
import { progressLabel } from "./StoryDisplay";

export function SegmentInspector({ port, projectId, segmentId, onPickHistory, onPickVersion, onRetryImage }: { port: StoryStudioPort; projectId: string; segmentId: string; onPickHistory(target: StoryImageImportTarget): void; onPickVersion(target: StoryImageImportTarget): void; onRetryImage(target: StoryImageImportTarget): void }) {
  const state = useStoryStudioStore();
  const project = state.projects.find((value) => value.id === projectId)!;
  const segment = project.segments.find((value) => value.id === segmentId)!;
  const first = storyConfirmedImage(segment.firstFrames);
  const last = storyConfirmedImage(segment.lastFrames);
  const latestFirst = segment.firstFrames.images.at(-1) ?? null;
  const latestLast = segment.lastFrames.images.at(-1) ?? null;
  const hasUnconfirmedFirst = latestFirst != null && latestFirst.id !== segment.firstFrames.confirmedImageId;
  const hasUnconfirmedLast = latestLast != null && latestLast.id !== segment.lastFrames.confirmedImageId;
  const progress = state.videoProgress[segment.id];
  const segmentIndex = project.segments.findIndex((value) => value.id === segment.id);
  const previousVideoAvailable = segmentIndex > 0 && project.segments[segmentIndex - 1]?.video != null;
  const referenceResourceIds = [
    ...segment.characterIds,
    ...segment.sceneIds,
    ...segment.propIds,
  ].filter((id) => {
    const resource = [...project.characters, ...project.scenes, ...project.props]
      .find((value) => value.id === id);
    return resource?.media.confirmedImageId != null;
  });
  const [userIdeas, setUserIdeas] = useState("");
  const [size, setSize] = useState<"768P" | "2K">("768P");
  const [showVideoRetry, setShowVideoRetry] = useState(false);
  const [showEditor, setShowEditor] = useState(false);
  return (
    <article className="story-segment-inspector">
      <header><div><span>{segment.kind === "transition" ? "转场片段" : "剧情片段"}</span><h3>{segment.title}</h3><p>{segment.synopsis}</p></div><div className="story-segment-inspector__heading-actions"><strong>{segment.seconds}s</strong><button disabled={state.busy || segment.attempt != null || segment.video != null} onClick={() => setShowEditor(true)} type="button">编辑分段</button></div></header>
      <div className="story-frame-pair">
        <FrameCard title={hasUnconfirmedFirst ? "首帧 · 待确认" : "首帧"} image={(hasUnconfirmedFirst ? latestFirst : first)?.previewUrl ?? null} empty="等待确认首帧" />
        <span aria-hidden="true">→</span>
        <FrameCard title={hasUnconfirmedLast ? "尾帧 · 待确认" : "尾帧"} image={(hasUnconfirmedLast ? latestLast : last)?.previewUrl ?? null} empty="可选尾帧" />
      </div>
      <div className="story-frame-actions">
        {segment.firstFrames.images.length > 0 && <button disabled={state.activeMediaTarget != null} onClick={() => onPickVersion({ kind: "frame", segmentId: segment.id, frameRole: "first" })} type="button">选择首帧版本</button>}
        {segment.lastFrames.images.length > 0 && <button disabled={state.activeMediaTarget != null} onClick={() => onPickVersion({ kind: "frame", segmentId: segment.id, frameRole: "last" })} type="button">选择尾帧版本</button>}
        <button disabled={!segment.detail || referenceResourceIds.length === 0 || state.activeMediaTarget != null || segment.attempt != null} onClick={() => void state.generateFrameImage(port, segment.id, "first", referenceResourceIds, userIdeas)} type="button">{state.activeMediaTarget === `frame:${segment.id}:first` ? "正在生成首帧…" : first ? "重新生成首帧" : "生成首帧"}</button>
        <button disabled={!segment.detail || referenceResourceIds.length === 0 || state.activeMediaTarget != null || segment.attempt != null} onClick={() => void state.generateFrameImage(port, segment.id, "last", referenceResourceIds, userIdeas)} type="button">{state.activeMediaTarget === `frame:${segment.id}:last` ? "正在生成尾帧…" : last ? "重新生成尾帧" : "生成尾帧"}</button>
        <button disabled={state.activeMediaTarget != null || segment.attempt != null} onClick={() => void state.importLocalImage(port, { kind: "frame", segmentId: segment.id, frameRole: "first" })} type="button">{state.activeMediaTarget === `import:frame:${segment.id}:first` ? "正在导入首帧…" : "导入本机首帧"}</button>
        <button disabled={state.activeMediaTarget != null || segment.attempt != null} onClick={() => void state.importLocalImage(port, { kind: "frame", segmentId: segment.id, frameRole: "last" })} type="button">{state.activeMediaTarget === `import:frame:${segment.id}:last` ? "正在导入尾帧…" : "导入本机尾帧"}</button>
        <button disabled={state.activeMediaTarget != null || segment.attempt != null} onClick={() => onPickHistory({ kind: "frame", segmentId: segment.id, frameRole: "first" })} type="button">从历史选择首帧</button>
        <button disabled={state.activeMediaTarget != null || segment.attempt != null} onClick={() => onPickHistory({ kind: "frame", segmentId: segment.id, frameRole: "last" })} type="button">从历史选择尾帧</button>
        {segment.firstFrames.generationAttemptId && <button className="is-warning" disabled={state.activeMediaTarget != null} onClick={() => onRetryImage({ kind: "frame", segmentId: segment.id, frameRole: "first" })} type="button">核对首帧任务后重试…</button>}
        {segment.lastFrames.generationAttemptId && <button className="is-warning" disabled={state.activeMediaTarget != null} onClick={() => onRetryImage({ kind: "frame", segmentId: segment.id, frameRole: "last" })} type="button">核对尾帧任务后重试…</button>}
        {last && <button className="is-destructive" disabled={state.activeMediaTarget != null || segment.attempt != null} onClick={() => void state.clearLastFrame(port, segment.id)} type="button">取消使用尾帧</button>}
      </div>
      {(hasUnconfirmedFirst || hasUnconfirmedLast) && <button className="story-confirm-frames" disabled={state.activeMediaTarget != null} onClick={() => void state.confirmLatestFrames(port, segment.id, latestLast != null)} type="button">确认使用最新首尾帧</button>}
      {segment.detail && <section className="story-shot-list"><h4>镜头时间线</h4>{segment.detail.shots.map((shot) => <div key={`${shot.start}-${shot.end}`}><span>{shot.start}–{shot.end}s</span><p>{shot.prompt}</p></div>)}</section>}
      {segment.video?.previewUrl && <video className="story-video-preview" controls preload="metadata" src={segment.video.previewUrl} />}
      {segment.archivedVideos.length > 0 && <details className="story-archived-videos"><summary>历史成片（{segment.archivedVideos.length}）</summary><div>{segment.archivedVideos.map((video, index) => <article key={`${video.contentToken ?? video.previewUrl ?? video.modelName}:${index}`}><strong>版本 {index + 1}</strong><small>{video.modelName}</small>{video.previewUrl ? <video controls preload="metadata" src={video.previewUrl} /> : <p>这个历史版本暂时无法预览。</p>}</article>)}</div></details>}
      {segment.video && <div className="story-video-redo"><p>重做会先把当前成片保留到创作历史，不会覆盖本机文件。</p><div><button disabled={state.busy} onClick={() => void state.archiveCompletedVideo(port, segment.id, false)} type="button">从首尾帧重做</button><button disabled={state.busy} onClick={() => void state.archiveCompletedVideo(port, segment.id, true)} type="button">按原视频修改</button></div></div>}
      {segment.error && <p className="story-segment-error">{segment.error}</p>}
      <footer>
        <textarea maxLength={1_000} onChange={(event) => setUserIdeas(event.target.value)} placeholder="本次视频生成的补充要求（可选）" value={userIdeas} />
        <select aria-label="分段时长" disabled={segment.attempt != null || segment.video != null || state.busy} onChange={(event) => void state.updateSegmentDuration(port, segment.id, Number(event.target.value))} value={segment.seconds}>{Array.from(new Set([...(project.models.supportedVideoDurations ?? Array.from({ length: 14 }, (_, index) => index + 2)), segment.seconds])).sort((left, right) => left - right).map((seconds) => <option key={seconds} value={seconds}>{seconds} 秒</option>)}</select>
        <select aria-label="视频引导方式" disabled={segment.attempt != null || segment.video != null || state.busy} onChange={(event) => void state.updateVideoGuidance(port, segment.id, event.target.value as "first_frame" | "first_and_last_frames" | "previous_video" | "source_video")} value={segment.videoGuidanceMode}><option value="first_frame">首帧</option><option disabled={last == null} value="first_and_last_frames">首尾帧</option><option disabled={!previousVideoAvailable} value="previous_video">续写上一段</option><option disabled={segment.archivedVideos.length === 0} value="source_video">修改原视频</option></select>
        <select onChange={(event) => setSize(event.target.value as "768P" | "2K")} value={size}><option>768P</option><option>2K</option></select>
        {segment.attempt && !segment.video ? segment.attempt.resumable ? <button className="story-primary-button" disabled={Boolean(progress)} onClick={() => void state.resumeVideo(port, segment.id)} type="button">{progress ? progressLabel(progress.status, progress.percent) : "查询原任务 / 恢复下载"}</button> : <button className="story-video-review-button" disabled={state.busy} onClick={() => setShowVideoRetry(true)} type="button">核对后允许重试…</button> : <button className="story-primary-button" disabled={!isStorySegmentReady(segment) || Boolean(progress)} onClick={() => void state.startVideo(port, segment.id, size, userIdeas)} type="button">{progress ? progressLabel(progress.status, progress.percent) : segment.video ? "已完成" : "生成视频"}</button>}
      </footer>
      {showVideoRetry && <StoryVideoRetrySheet onClose={() => setShowVideoRetry(false)} port={port} segmentId={segment.id} />}
      {showEditor && <StorySegmentEditorSheet onClose={() => setShowEditor(false)} port={port} projectId={project.id} segmentId={segment.id} />}
    </article>
  );
}

export function StoryPlaylistSheet({ project, onClose }: { project: StoryProject; onClose(): void }) {
  const playable = project.segments.flatMap((segment, index) => segment.video?.previewUrl ? [{
    segmentId: segment.id,
    title: segment.title,
    index,
    url: segment.video.previewUrl,
  }] : []);
  const [currentIndex, setCurrentIndex] = useState(0);
  const current = playable[currentIndex];
  if (!current) return null;
  return <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) onClose(); }}><section aria-label="连续播放剧情" aria-modal="true" className="story-sheet story-playlist-sheet" role="dialog"><header><div><span>▶</span><div><h2>连续播放剧情</h2><p>按项目分段顺序播放已完成视频；尚未完成的分段会跳过。</p></div></div><button aria-label="关闭" onClick={onClose} type="button">×</button></header><div className="story-playlist-player"><video autoPlay controls key={current.segmentId} onEnded={() => { if (currentIndex + 1 < playable.length) setCurrentIndex(currentIndex + 1); }} preload="auto" src={current.url} /><div><strong>{String(current.index + 1).padStart(2, "0")} · {current.title}</strong><span>{currentIndex + 1} / {playable.length} 个已完成分段</span></div></div><ol>{playable.map((item, index) => <li className={index === currentIndex ? "is-playing" : ""} key={item.segmentId}><button onClick={() => setCurrentIndex(index)} type="button"><span>{String(item.index + 1).padStart(2, "0")}</span><strong>{item.title}</strong>{index === currentIndex && <small>正在播放</small>}</button></li>)}</ol><footer><button disabled={currentIndex === 0} onClick={() => setCurrentIndex((value) => value - 1)} type="button">上一段</button><button disabled={currentIndex + 1 >= playable.length} onClick={() => setCurrentIndex((value) => value + 1)} type="button">下一段</button><button onClick={onClose} type="button">完成</button></footer></section></div>;
}

function StorySegmentEditorSheet({ port, projectId, segmentId, onClose }: { port: StoryStudioPort; projectId: string; segmentId: string; onClose(): void }) {
  const state = useStoryStudioStore();
  const project = state.projects.find((value) => value.id === projectId)!;
  const original = project.segments.find((value) => value.id === segmentId)!;
  const [draft, setDraft] = useState<StorySegmentEditDraft>(() => ({
    segmentId: original.id,
    title: original.title,
    synopsis: original.synopsis,
    kind: original.kind,
    seconds: original.seconds,
    detail: original.detail == null ? null : structuredClone(original.detail),
    characterIds: [...original.characterIds],
    sceneIds: [...original.sceneIds],
    propIds: [...original.propIds],
    videoGuidanceMode: original.videoGuidanceMode,
    relations: project.relations.filter((value) => value.segmentId === original.id).map((value) => ({
      id: value.id,
      characterId: value.characterId,
      sceneId: value.sceneId,
      action: value.action,
      position: value.position,
      startSecond: value.startSecond,
      endSecond: value.endSecond,
    })),
  }));
  const resources = [
    ...project.characters.map((value) => ({ id: value.id, name: value.name, kind: "character" as const })),
    ...project.scenes.map((value) => ({ id: value.id, name: value.name, kind: "scene" as const })),
    ...project.props.map((value) => ({ id: value.id, name: value.name, kind: "prop" as const })),
  ];
  const valid = draft.title.trim().length > 0
    && draft.title.length <= 120
    && draft.synopsis.length <= 2_000
    && draft.characterIds.length + draft.sceneIds.length + draft.propIds.length <= 8
    && (draft.detail == null || (draft.detail.firstFramePrompt.trim().length > 0
      && draft.detail.shots.length > 0
      && draft.detail.shots.every((shot) => shot.prompt.trim() && shot.start >= 0 && shot.end <= draft.seconds && shot.end > shot.start)))
    && draft.relations.every((relation) => relation.startSecond >= 0
      && relation.endSecond <= draft.seconds
      && relation.endSecond > relation.startSecond
      && draft.characterIds.includes(relation.characterId)
      && draft.sceneIds.includes(relation.sceneId));
  const setResource = (kind: "character" | "scene" | "prop", id: string, enabled: boolean) => {
    const key = kind === "character" ? "characterIds" : kind === "scene" ? "sceneIds" : "propIds";
    setDraft((current) => {
      const ids = enabled ? [...new Set([...current[key], id])] : current[key].filter((value) => value !== id);
      const relations = enabled || kind === "prop"
        ? current.relations
        : current.relations.filter((value) => kind === "character" ? value.characterId !== id : value.sceneId !== id);
      return { ...current, [key]: ids, relations };
    });
  };
  const changeDuration = (seconds: number) => setDraft((current) => ({
    ...current,
    seconds,
    detail: null,
    relations: current.relations.map((relation) => {
      const startSecond = Math.min(relation.startSecond, Math.max(0, seconds - 1));
      return { ...relation, startSecond, endSecond: Math.max(startSecond + 1, Math.min(relation.endSecond, seconds)) };
    }),
  }));
  const addRelation = () => {
    const characterId = draft.characterIds[0];
    const sceneId = draft.sceneIds[0];
    if (!characterId || !sceneId || draft.relations.length >= 8) return;
    setDraft((current) => ({ ...current, relations: [...current.relations, {
      id: crypto.randomUUID(), characterId, sceneId, action: "", position: "", startSecond: 0, endSecond: current.seconds,
    }] }));
  };
  const updateRelation = (index: number, change: Partial<StorySegmentRelationEdit>) => setDraft((current) => ({
    ...current,
    relations: current.relations.map((value, relationIndex) => relationIndex === index ? { ...value, ...change } : value),
  }));
  const updateDetail = (change: Partial<NonNullable<StorySegmentEditDraft["detail"]>>) => setDraft((current) => ({
    ...current,
    detail: current.detail ? { ...current.detail, ...change } : null,
  }));
  const save = async () => {
    if (await state.updateSegment(port, draft)) onClose();
  };
  return <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget && !state.busy) onClose(); }}><section aria-label="编辑分段" aria-modal="true" className="story-sheet story-segment-editor" role="dialog"><header><div><span>✎</span><div><h2>编辑分段</h2><p>关系是生成上下文的事实源；保存后需要重新确认受影响的首尾帧。</p></div></div><button aria-label="关闭" disabled={state.busy} onClick={onClose} type="button">×</button></header><div className="story-segment-editor__body"><label>分段标题<input maxLength={120} onChange={(event) => setDraft((value) => ({ ...value, title: event.target.value }))} value={draft.title} /></label><div className="story-segment-editor__row"><label>分段类型<select onChange={(event) => setDraft((value) => ({ ...value, kind: event.target.value as "story" | "transition" }))} value={draft.kind}><option value="story">剧情</option><option value="transition">转场</option></select></label><label>时长<select onChange={(event) => changeDuration(Number(event.target.value))} value={draft.seconds}>{Array.from(new Set([...(project.models.supportedVideoDurations ?? Array.from({ length: 14 }, (_, index) => index + 2)), draft.seconds])).sort((left, right) => left - right).map((seconds) => <option key={seconds} value={seconds}>{seconds} 秒</option>)}</select></label></div><label>本段剧情<textarea maxLength={2_000} onChange={(event) => setDraft((value) => ({ ...value, synopsis: event.target.value }))} rows={4} value={draft.synopsis} /></label><fieldset><legend>分段外键（人物 / 场景 / 道具，合计最多 8 个）</legend>{resources.map((resource) => { const ids = resource.kind === "character" ? draft.characterIds : resource.kind === "scene" ? draft.sceneIds : draft.propIds; return <label key={resource.id}><input checked={ids.includes(resource.id)} disabled={!ids.includes(resource.id) && draft.characterIds.length + draft.sceneIds.length + draft.propIds.length >= 8} onChange={(event) => setResource(resource.kind, resource.id, event.target.checked)} type="checkbox" />{resource.name} · {resource.kind === "character" ? "人物" : resource.kind === "scene" ? "场景" : "道具"}</label>; })}</fieldset><section className="story-relation-editor"><header><div><strong>人物—场景关联表</strong><small>动作、空间位置和有效时间会进入生成上下文。</small></div><button disabled={draft.characterIds.length === 0 || draft.sceneIds.length === 0 || draft.relations.length >= 8} onClick={addRelation} type="button">添加关系</button></header>{draft.relations.map((relation, index) => <article key={relation.id}><div className="story-segment-editor__row"><label>人物<select onChange={(event) => updateRelation(index, { characterId: event.target.value })} value={relation.characterId}>{project.characters.filter((value) => draft.characterIds.includes(value.id)).map((value) => <option key={value.id} value={value.id}>{value.name}</option>)}</select></label><label>场景<select onChange={(event) => updateRelation(index, { sceneId: event.target.value })} value={relation.sceneId}>{project.scenes.filter((value) => draft.sceneIds.includes(value.id)).map((value) => <option key={value.id} value={value.id}>{value.name}</option>)}</select></label></div><label>动作与互动<input maxLength={400} onChange={(event) => updateRelation(index, { action: event.target.value })} value={relation.action} /></label><label>空间位置<input maxLength={400} onChange={(event) => updateRelation(index, { position: event.target.value })} value={relation.position} /></label><div className="story-segment-editor__row"><label>开始秒<input max={draft.seconds - 1} min={0} onChange={(event) => updateRelation(index, { startSecond: Number(event.target.value) })} type="number" value={relation.startSecond} /></label><label>结束秒<input max={draft.seconds} min={1} onChange={(event) => updateRelation(index, { endSecond: Number(event.target.value) })} type="number" value={relation.endSecond} /></label></div><button className="is-destructive" onClick={() => setDraft((current) => ({ ...current, relations: current.relations.filter((_, relationIndex) => relationIndex !== index) }))} type="button">移除关系</button></article>)}</section>{draft.detail ? <section className="story-detail-editor"><header><strong>镜头计划</strong><button onClick={() => setDraft((value) => ({ ...value, detail: null }))} type="button">清除计划</button></header><label>首帧提示词<textarea maxLength={3_000} onChange={(event) => updateDetail({ firstFramePrompt: event.target.value })} rows={3} value={draft.detail.firstFramePrompt} /></label><label>尾帧提示词<textarea maxLength={3_000} onChange={(event) => updateDetail({ lastFramePrompt: event.target.value || null })} rows={3} value={draft.detail.lastFramePrompt ?? ""} /></label>{draft.detail.shots.map((shot, index) => <label key={`${shot.start}-${shot.end}-${index}`}>镜头 {shot.start}–{shot.end} 秒<textarea maxLength={2_000} onChange={(event) => updateDetail({ shots: draft.detail!.shots.map((value, shotIndex) => shotIndex === index ? { ...value, prompt: event.target.value } : value) })} rows={3} value={shot.prompt} /></label>)}<label>入镜衔接<input maxLength={1_000} onChange={(event) => updateDetail({ continuityIn: event.target.value })} value={draft.detail.continuityIn} /></label><label>出镜衔接<input maxLength={1_000} onChange={(event) => updateDetail({ continuityOut: event.target.value })} value={draft.detail.continuityOut} /></label><label>声音<input maxLength={1_000} onChange={(event) => updateDetail({ audio: event.target.value })} value={draft.detail.audio} /></label><label>一致性约束<textarea maxLength={2_000} onChange={(event) => updateDetail({ constraints: event.target.value })} rows={3} value={draft.detail.constraints} /></label></section> : <button className="story-secondary-button" onClick={() => setDraft((value) => ({ ...value, detail: { firstFramePrompt: "", lastFramePrompt: null, shots: [{ start: 0, end: value.seconds, prompt: "" }], continuityIn: "", continuityOut: "", audio: "", constraints: "" } }))} type="button">手动编写镜头计划</button>}</div><footer><small>保存不会覆盖媒体文件、生成任务或历史记录。</small><div><button disabled={state.busy} onClick={onClose} type="button">取消</button><button className="story-primary-button" disabled={state.busy || !valid} onClick={() => void save()} type="button">{state.busy ? "正在保存…" : "保存分段"}</button></div></footer></section></div>;
}

function FrameCard({ title, image, empty }: { title: string; image: string | null; empty: string }) {
  return <figure><figcaption>{title}</figcaption>{image ? <img alt={title} src={image} /> : <div><span>▧</span><small>{empty}</small></div>}</figure>;
}

export function StoryImageHistorySheet({ mediaPort, port, target, onClose }: { mediaPort: MediaStudioPort; port: StoryStudioPort; target: StoryImageImportTarget; onClose(): void }) {
  const state = useStoryStudioStore();
  useEffect(() => {
    void state.loadStoryImageHistory(mediaPort);
  }, [mediaPort, state.loadStoryImageHistory]);
  const select = async (recordId: string, contentToken: string) => {
    await useStoryStudioStore.getState().importHistoryImage(port, target, recordId, contentToken);
    if (!useStoryStudioStore.getState().error) onClose();
  };
  return (
    <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) onClose(); }}>
      <section aria-label="从 AI 创作历史选择" aria-modal="true" className="story-sheet story-history-sheet" role="dialog">
        <header><div><span>▧</span><div><h2>从 AI 创作历史选择</h2><p>图片会复制到当前剧情项目并立即确认使用。</p></div></div><button aria-label="关闭" onClick={onClose} type="button">×</button></header>
        <div className="story-history-grid">
          {state.storyImageHistoryLoading ? <div className="story-studio__loading"><span className="mini-spinner" />正在读取创作历史…</div> : state.storyImageHistory.length === 0 ? <p>还没有可用的图片创作记录。</p> : state.storyImageHistory.flatMap((item) => item.images.map((asset) => (
            <button disabled={state.activeMediaTarget != null} key={`${item.id}:${asset.id}`} onClick={() => void select(item.id, asset.contentToken)} type="button">
              {asset.previewUrl ? <img alt={asset.revisedPrompt || item.prompt} src={asset.previewUrl} /> : <span>图片</span>}
              <small>{asset.revisedPrompt || item.prompt}</small>
            </button>
          )))}
        </div>
      </section>
    </div>
  );
}

export function StoryImageRetrySheet({ port, target, onClose }: { port: StoryStudioPort; target: StoryImageImportTarget; onClose(): void }) {
  const state = useStoryStudioStore();
  const confirm = async () => {
    await state.allowImageRetry(port, target);
    if (!useStoryStudioStore.getState().error) onClose();
  };
  return <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) onClose(); }}><section aria-label="确认已核对图片任务？" aria-modal="true" className="story-sheet" role="dialog"><header><div><span>!</span><div><h2>确认已核对图片任务？</h2><p>这是防止重复提交和重复计费的安全步骤。</p></div></div><button aria-label="关闭" onClick={onClose} type="button">×</button></header><div className="story-sheet__body"><p className="story-retry-warning">只有确认服务商没有生成可用结果后才应解锁。下一次点击生成会重新提交，并可能再次计费。</p></div><footer><button onClick={onClose} type="button">取消</button><button className="story-retry-confirm" disabled={state.activeMediaTarget != null} onClick={() => void confirm()} type="button">确认未生成，允许重试</button></footer></section></div>;
}

function StoryVideoRetrySheet({ port, segmentId, onClose }: { port: StoryStudioPort; segmentId: string; onClose(): void }) {
  const state = useStoryStudioStore();
  const confirm = async () => {
    await state.allowVideoRetry(port, segmentId);
    if (!useStoryStudioStore.getState().error) onClose();
  };
  return <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) onClose(); }}><section aria-label="确认已核对原视频任务？" aria-modal="true" className="story-sheet" role="dialog"><header><div><span>!</span><div><h2>确认已核对原视频任务？</h2><p>本操作不会立即向服务商重新提交。</p></div></div><button aria-label="关闭" onClick={onClose} type="button">×</button></header><div className="story-sheet__body"><p className="story-retry-warning">只有确认原任务失败或未创建时才应重试。后续再次生成可能扣费，旧任务记录会保留。</p></div><footer><button onClick={onClose} type="button">取消</button><button className="story-retry-confirm" disabled={state.busy} onClick={() => void confirm()} type="button">已核对，允许重新生成</button></footer></section></div>;
}
