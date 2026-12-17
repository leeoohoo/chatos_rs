import { useEffect, useMemo, useState } from "react";
import type { MediaStudioPort } from "../../media-studio/ports/MediaStudioPort";
import { isStorySegmentReady, storyConfirmedImage } from "../domain/storyStudio";
import { useStoryStudioStore } from "../application/storyStudioStore";
import type { StoryImageImportTarget, StoryStudioPort } from "../ports/StoryStudioPort";
import "./storyStudio.css";
import { StoryMediaBatchPreviewSheet, StoryMediaBatchPanel } from "./StoryMediaBatches";
import {
  SegmentInspector,
  StoryPlaylistSheet,
  StoryImageHistorySheet,
  StoryImageRetrySheet,
} from "./StorySegmentInspector";
import {
  PlanningStatus,
  StoryPlanningHistoryPanel,
  PlanningTextRows,
  PlanningRecoveryBanner,
  recoverablePlanningRun,
  planningActionLabel,
  planningIsActive,
} from "./StoryPlanningHistory";

interface StoryStudioViewProps {
  ownerUserId: string;
  mediaPort: MediaStudioPort;
  port: StoryStudioPort;
}

export function StoryStudioView({ ownerUserId, mediaPort, port }: StoryStudioViewProps) {
  const state = useStoryStudioStore();
  const [showCreate, setShowCreate] = useState(false);
  const [settingsProjectId, setSettingsProjectId] = useState<string | null>(null);
  const [factsProjectId, setFactsProjectId] = useState<string | null>(null);

  useEffect(() => {
    void state.activate(port, mediaPort, ownerUserId);
    return () => state.deactivate(port);
  }, [mediaPort, ownerUserId, port, state.activate, state.deactivate]);

  const project = state.projects.find((value) => value.id === state.selectedProjectId) ?? null;
  return (
    <section className="story-studio" aria-label="剧情模式">
      <aside className="story-studio__projects">
        <header>
          <span><strong>剧情项目</strong><small>{state.projects.length} 个项目</small></span>
          <button aria-label="新建剧情项目" onClick={() => setShowCreate(true)} type="button">＋</button>
        </header>
        <div className="story-studio__project-list">
          {state.loading && state.projects.length === 0 ? (
            <div className="story-studio__loading"><span className="mini-spinner" />正在读取项目…</div>
          ) : state.projects.length === 0 ? (
            <div className="story-studio__empty-list"><span>▤</span><p>从一段原文开始制作完整剧情视频。</p></div>
          ) : state.projects.map((item) => (
            <button
              className={item.id === state.selectedProjectId ? "is-selected" : ""}
              key={item.id}
              onClick={() => void state.selectProject(port, item.id)}
              type="button"
            >
              <span aria-hidden="true">▤</span>
              <span><strong>{item.title}</strong><small>{projectStage(item)}</small></span>
            </button>
          ))}
          {state.projectNextCursor && <button className="story-studio__load-more" disabled={state.loading} onClick={() => void state.loadMoreProjects(port)} type="button">{state.loading ? "正在读取…" : "加载更早剧情"}</button>}
        </div>
        {state.unreadableCount > 0 && <p className="story-studio__warning">{state.unreadableCount} 个损坏项目已隔离</p>}
      </aside>
      <main className="story-studio__main">
        {state.error && (
          <div className="story-studio__error" role="alert">
            <span>{state.error}</span>
            <button onClick={state.clearError} type="button">关闭</button>
          </div>
        )}
        {project ? <ProjectWorkspace mediaPort={mediaPort} onOpenFacts={() => setFactsProjectId(project.id)} onOpenSettings={() => setSettingsProjectId(project.id)} port={port} projectId={project.id} /> : (
          <div className="story-studio__welcome">
            <span aria-hidden="true">✦</span>
            <h2>把故事变成可控的镜头</h2>
            <p>剧情规划、角色场景素材、首尾帧和分段视频都保存在本机项目中。</p>
            <button onClick={() => setShowCreate(true)} type="button">新建剧情项目</button>
          </div>
        )}
      </main>
      {showCreate && <StoryProjectSheet onClose={() => setShowCreate(false)} port={port} />}
      {settingsProjectId && <StoryProjectSheet onClose={() => setSettingsProjectId(null)} port={port} projectId={settingsProjectId} />}
      {factsProjectId && <StoryProjectFactsSheet onClose={() => setFactsProjectId(null)} projectId={factsProjectId} />}
    </section>
  );
}

function ProjectWorkspace({ mediaPort, onOpenFacts, onOpenSettings, port, projectId }: { mediaPort: MediaStudioPort; onOpenFacts(): void; onOpenSettings(): void; port: StoryStudioPort; projectId: string }) {
  const state = useStoryStudioStore();
  const project = state.projects.find((value) => value.id === projectId)!;
  const [source, setSource] = useState(project.source);
  const [style, setStyle] = useState(project.style);
  const [ratio, setRatio] = useState(project.ratio);
  const [ideas, setIdeas] = useState("");

  useEffect(() => {
    setSource(project.source);
    setStyle(project.style);
    setRatio(project.ratio);
  }, [project.id, project.ratio, project.source, project.style]);

  const sourceLocked = project.segments.length > 0;
  const dirty = source !== project.source || style !== project.style || ratio !== project.ratio;
  const planning = state.planningProgress[project.id] ?? null;
  const isPlanning = state.busy && planningIsActive(planning);
  const recoverable = !state.busy
    ? recoverablePlanningRun(state.planningRuns[project.id] ?? [], project.baseFingerprint)
    : null;
  const save = () => state.saveSource(port, { source, style, ratio });
  const planOutline = async () => {
    if (dirty) await useStoryStudioStore.getState().saveSource(port, { source, style, ratio });
    if (useStoryStudioStore.getState().error) return;
    await useStoryStudioStore.getState().startPlanning(port, "outline", [], ideas);
  };

  return (
    <div className="story-project">
      <header className="story-project__header">
        <div><p>STORY PROJECT</p><h2>{project.title}</h2><span>{project.description || "未填写项目说明"}</span></div>
        <div className="story-project__summary">
          <span><strong>{project.characters.length + project.scenes.length + project.props.length}</strong>素材</span>
          <span><strong>{project.segments.length}</strong>分段</span>
          <span><strong>{project.segments.filter((segment) => segment.video).length}</strong>成片</span>
          <button aria-label="剧情资料" onClick={onOpenFacts} type="button">资料</button>
          <button aria-label="剧情设置" disabled={state.busy} onClick={onOpenSettings} type="button">设置</button>
        </div>
      </header>
      <StoryPlanningHistoryPanel port={port} projectId={project.id} />
      {recoverable && <PlanningRecoveryBanner port={port} run={recoverable} />}
      {project.segments.length === 0 ? (
        <div className="story-source-workspace">
          <section className="story-source-card">
            <header><div><h3>故事原文</h3><p>保存后由规划 Agent 按 macOS 同一套规则拆分素材与镜头。</p></div><span>{source.length.toLocaleString()} / 80,000</span></header>
            <textarea
              aria-label="故事原文"
              disabled={state.busy || sourceLocked}
              maxLength={80_000}
              onChange={(event) => setSource(event.target.value)}
              placeholder="粘贴小说、脚本、分镜大纲或创意描述…"
              value={source}
            />
          </section>
          <aside className="story-source-settings">
            <h3>画面设定</h3>
            <label>整体风格<textarea disabled={state.busy} maxLength={2_000} onChange={(event) => setStyle(event.target.value)} value={style} /></label>
            <label>画面比例<select disabled={state.busy} onChange={(event) => setRatio(event.target.value)} value={ratio}>
              {["16:9", "9:16", "1:1", "4:3", "3:4", "21:9"].map((value) => <option key={value}>{value}</option>)}
            </select></label>
            <label>本次补充要求<textarea disabled={state.busy} maxLength={2_000} onChange={(event) => setIdeas(event.target.value)} placeholder="例如：保持克制的悬疑节奏" value={ideas} /></label>
            <button className="story-secondary-button" disabled={!dirty || state.busy} onClick={() => void save()} type="button">保存原文</button>
            {planning && <PlanningStatus progress={planning} />}
            <button className="story-primary-button" disabled={!source.trim() || state.busy} onClick={() => void planOutline()} type="button">
              {isPlanning ? <><span className="mini-spinner" />{planningActionLabel(planning)}</> : "生成剧情规划"}
            </button>
          </aside>
        </div>
      ) : <PlannedStoryWorkspace mediaPort={mediaPort} port={port} projectId={project.id} />}
    </div>
  );
}

function StoryProjectFactsSheet({ projectId, onClose }: { projectId: string; onClose(): void }) {
  const project = useStoryStudioStore((state) => state.projects.find((value) => value.id === projectId))!;
  const [section, setSection] = useState<"narrative" | "direction" | "profiles" | "relations">("narrative");
  const resourceName = (id: string) => [...project.characters, ...project.scenes, ...project.props]
    .find((value) => value.id === id)?.name ?? id;
  const segmentName = (id: string) => project.segments.find((value) => value.id === id)?.title ?? id;
  return <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) onClose(); }}><section aria-label="剧情资料" aria-modal="true" className="story-sheet story-facts-sheet" role="dialog"><header><div><span>⌘</span><div><h2>剧情资料</h2><p>直接读取当前项目的原文、视觉方向、文字画像和关系事实。</p></div></div><button aria-label="关闭" onClick={onClose} type="button">×</button></header><nav aria-label="剧情资料分类">{([ ["narrative", "剧情原文"], ["direction", "视觉基调"], ["profiles", "角色画像"], ["relations", "关系图谱"] ] as const).map(([id, label]) => <button aria-selected={section === id} className={section === id ? "is-selected" : ""} key={id} onClick={() => setSection(id)} type="button">{label}</button>)}</nav><div className="story-facts-sheet__body">{section === "narrative" && <><section><h3>剧情摘要</h3><p>{project.summary || "尚未生成剧情摘要。"}</p></section><section><h3>完整原文</h3><pre>{project.source || "尚未填写剧情原文。"}</pre></section></>}{section === "direction" && <><section><h3>画面风格</h3><p>{project.style}</p></section><dl><div><dt>画面比例</dt><dd>{project.ratio}</dd></div><div><dt>文本规划模型</dt><dd>{project.models.textModelId}</dd></div><div><dt>图片生成模型</dt><dd>{project.models.imageModelId}</dd></div><div><dt>视频生成模型</dt><dd>{project.models.videoModelId}</dd></div><div><dt>支持时长</dt><dd>{project.models.supportedVideoDurations?.map((value) => `${value}s`).join(" · ") || "按当前模型运行时核对"}</dd></div></dl></>}{section === "profiles" && <div className="story-profile-list">{project.characters.map((character) => <article key={character.id}><header><strong>{character.name}</strong><span>{character.profile.isProtagonist ? "主角" : "人物"}</span></header><PlanningTextRows rows={[["剧情身份", character.profile.roleInStory], ["外貌", character.profile.appearance], ["性格", character.profile.personality], ["动机", character.profile.motivation], ["人物关系", character.profile.relationships], ["服装", character.profile.costume], ["一致性约束", character.profile.consistencyNotes], ["画面提示", character.imagePrompt]]} /></article>)}{project.scenes.map((scene) => <article key={scene.id}><header><strong>{scene.name}</strong><span>场景</span></header><PlanningTextRows rows={[["剧情作用", scene.profile.roleInStory], ["场景设定", scene.profile.setting], ["空间布局", scene.profile.spatialLayout], ["光线与色彩", scene.profile.lightingAndPalette], ["关键元素", scene.profile.keyElements], ["氛围", scene.profile.atmosphere], ["一致性约束", scene.profile.consistencyNotes], ["画面提示", scene.imagePrompt]]} /></article>)}{project.props.map((prop) => <article key={prop.id}><header><strong>{prop.name}</strong><span>道具</span></header><PlanningTextRows rows={[["描述", prop.description], ["画面提示", prop.imagePrompt]]} /></article>)}{project.characters.length + project.scenes.length + project.props.length === 0 && <p>还没有人物、场景或道具画像。</p>}</div>}{section === "relations" && <div className="story-relation-facts">{project.segments.map((segment) => <article key={segment.id}><header><strong>{segment.title}</strong><span>{segment.seconds} 秒</span></header><dl><div><dt>人物</dt><dd>{segment.characterIds.map(resourceName).join("、") || "无"}</dd></div><div><dt>场景</dt><dd>{segment.sceneIds.map(resourceName).join("、") || "无"}</dd></div><div><dt>道具</dt><dd>{segment.propIds.map(resourceName).join("、") || "无"}</dd></div></dl>{project.relations.filter((value) => value.segmentId === segment.id).map((relation) => <p key={relation.id}><strong>{resourceName(relation.characterId)} → {resourceName(relation.sceneId)}</strong><span>{relation.startSecond}–{relation.endSecond}s · {relation.action || "未填写动作"} · {relation.position || "未填写位置"}</span></p>)}</article>)}{project.segments.length === 0 && <p>还没有分段引用关系。</p>}<small>关系共 {project.relations.length} 条，分段标题由 canonical 项目读取：{project.relations.length > 0 ? [...new Set(project.relations.map((value) => segmentName(value.segmentId)))].join("、") : "无"}</small></div>}</div><footer><button onClick={onClose} type="button">完成</button></footer></section></div>;
}

function PlannedStoryWorkspace({ mediaPort, port, projectId }: { mediaPort: MediaStudioPort; port: StoryStudioPort; projectId: string }) {
  const state = useStoryStudioStore();
  const project = state.projects.find((value) => value.id === projectId)!;
  const [selectedSegment, setSelectedSegment] = useState<string | null>(project.segments[0]?.id ?? null);
  const segment = project.segments.find((value) => value.id === selectedSegment) ?? project.segments[0];
  const resources = [...project.characters, ...project.scenes, ...project.props];
  const planning = state.planningProgress[project.id] ?? null;
  const isRefining = state.busy && planning?.stage === "refine" && planningIsActive(planning);
  const [historyTarget, setHistoryTarget] = useState<StoryImageImportTarget | null>(null);
  const [retryTarget, setRetryTarget] = useState<StoryImageImportTarget | null>(null);
  const [showBatchPreview, setShowBatchPreview] = useState(false);
  const [deleteSegmentId, setDeleteSegmentId] = useState<string | null>(null);
  const [editingResourceId, setEditingResourceId] = useState<string | null>(null);
  const [versionTarget, setVersionTarget] = useState<StoryImageImportTarget | null>(null);
  const [showPlaylist, setShowPlaylist] = useState(false);
  const hasUnresolvedJobs = resources.some((value) => value.media.generationAttemptId != null)
    || project.segments.some((value) => value.attempt != null
      || value.firstFrames.generationAttemptId != null
      || value.lastFrames.generationAttemptId != null);
  const structureLocked = state.busy
    || state.activeMediaTarget != null
    || hasUnresolvedJobs
    || project.segments.some((value) => value.video != null);
  const selectedIndex = segment
    ? project.segments.findIndex((value) => value.id === segment.id)
    : -1;
  const mutateStructure = async (
    operation: "add" | "delete" | "move",
    segmentId?: string,
    offset?: -1 | 1,
  ) => {
    const saved = await state.updateSegmentStructure(port, { operation, segmentId, offset });
    if (!saved) return;
    if (operation === "add") setSelectedSegment(saved.segments.at(-1)?.id ?? null);
    else if (operation === "delete") setSelectedSegment(saved.segments[0]?.id ?? null);
  };

  return (
    <div className="story-plan-workspace">
      {planning && <PlanningStatus progress={planning} />}
      <StoryMediaBatchPanel port={port} projectId={project.id} />
      <section className="story-resource-strip">
        <header><div><h3>角色与场景</h3><p>规划生成的素材事实源</p></div><div className="story-resource-strip__actions">{project.segments.some((value) => value.video != null) && <button onClick={() => setShowPlaylist(true)} type="button">连续播放</button>}<button disabled={state.busy} onClick={() => setShowBatchPreview(true)} type="button">批量制作</button><button disabled={state.busy || project.segments.length === 0} onClick={() => void state.startPlanning(port, "refine", project.segments.map((value) => value.id), "")} type="button">{isRefining ? planningActionLabel(planning) : "细化全部镜头"}</button></div></header>
        <div>{resources.map((resource) => {
          const image = storyConfirmedImage(resource.media);
          const latest = resource.media.images.at(-1) ?? null;
          const hasUnconfirmedLatest = latest != null && latest.id !== resource.media.confirmedImageId;
          const target = `resource:${resource.id}`;
          const displayed = hasUnconfirmedLatest ? latest : image;
          const importTarget = `import:resource:${resource.id}`;
          return <article key={resource.id}>{displayed?.previewUrl ? <img alt={resource.name} src={displayed.previewUrl} /> : <span>◇</span>}<strong>{resource.name}{hasUnconfirmedLatest ? " · 待确认" : ""}</strong><small>{resource.media.generationAttemptId ? "上次图片提交状态待核对" : resource.imagePrompt || ("description" in resource ? resource.description : "等待素材描述")}</small><button disabled={structureLocked} onClick={() => setEditingResourceId(resource.id)} type="button">编辑素材描述</button>{resource.media.images.length > 0 && <button disabled={state.activeMediaTarget != null} onClick={() => setVersionTarget({ kind: "resource", resourceId: resource.id })} type="button">选择图片版本</button>}{hasUnconfirmedLatest && <button disabled={state.activeMediaTarget != null} onClick={() => void state.confirmLatestResources(port, [resource.id])} type="button">使用最新版本</button>}<button disabled={state.activeMediaTarget != null || resource.media.generationAttemptId != null} onClick={() => void state.importLocalImage(port, { kind: "resource", resourceId: resource.id })} type="button">{state.activeMediaTarget === importTarget ? "正在导入…" : "导入本机图片"}</button><button disabled={state.activeMediaTarget != null || resource.media.generationAttemptId != null} onClick={() => setHistoryTarget({ kind: "resource", resourceId: resource.id })} type="button">从创作历史选择</button>{resource.media.generationAttemptId && <button className="is-warning" disabled={state.activeMediaTarget != null} onClick={() => setRetryTarget({ kind: "resource", resourceId: resource.id })} type="button">核对后允许重试…</button>}<button disabled={state.activeMediaTarget != null || resource.media.generationAttemptId != null} onClick={() => void state.generateAssetImage(port, resource.id, "")} type="button">{state.activeMediaTarget === target ? "生成中…" : image ? "再生成" : "生成素材"}</button></article>;
        })}</div>
      </section>
      <div className="story-segment-layout">
        <nav aria-label="剧情分段">
          <header><span><strong>全剧时间线</strong><small>{project.segments.length} 个分段</small></span><button aria-label="添加剧情分段" disabled={structureLocked || !project.source.trim()} onClick={() => void mutateStructure("add")} type="button">＋</button></header>
          <div>{project.segments.map((item, index) => <button className={item.id === segment?.id ? "is-selected" : ""} key={item.id} onClick={() => setSelectedSegment(item.id)} type="button"><span>{String(index + 1).padStart(2, "0")}</span><span><strong>{item.title}</strong><small>{item.seconds} 秒 · {segmentState(item)}</small></span></button>)}</div>
          {segment && <footer><button aria-label="上移分段" disabled={structureLocked || selectedIndex <= 0} onClick={() => void mutateStructure("move", segment.id, -1)} type="button">↑</button><button aria-label="下移分段" disabled={structureLocked || selectedIndex < 0 || selectedIndex + 1 >= project.segments.length} onClick={() => void mutateStructure("move", segment.id, 1)} type="button">↓</button><button aria-label="删除分段" className="is-destructive" disabled={structureLocked} onClick={() => setDeleteSegmentId(segment.id)} type="button">删除</button></footer>}
        </nav>
        {segment && <SegmentInspector onPickHistory={setHistoryTarget} onPickVersion={setVersionTarget} onRetryImage={setRetryTarget} port={port} projectId={project.id} segmentId={segment.id} />}
      </div>
      {historyTarget && <StoryImageHistorySheet mediaPort={mediaPort} onClose={() => setHistoryTarget(null)} port={port} target={historyTarget} />}
      {retryTarget && <StoryImageRetrySheet onClose={() => setRetryTarget(null)} port={port} target={retryTarget} />}
      {showBatchPreview && <StoryMediaBatchPreviewSheet onClose={() => setShowBatchPreview(false)} port={port} project={project} />}
      {editingResourceId && <StoryResourcePromptSheet onClose={() => setEditingResourceId(null)} port={port} projectId={project.id} resourceId={editingResourceId} />}
      {versionTarget && <StoryImageVersionsSheet onClose={() => setVersionTarget(null)} port={port} projectId={project.id} target={versionTarget} />}
      {showPlaylist && <StoryPlaylistSheet onClose={() => setShowPlaylist(false)} project={project} />}
      {deleteSegmentId && <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) setDeleteSegmentId(null); }}><section aria-label="删除这个分段？" aria-modal="true" className="story-sheet" role="dialog"><header><div><span>!</span><div><h2>删除这个分段？</h2><p>删除后会重新检查全剧衔接。</p></div></div><button aria-label="关闭" onClick={() => setDeleteSegmentId(null)} type="button">×</button></header><div className="story-sheet__body"><p className="story-retry-warning">其他分段的详细镜头计划需要重新细化；已有素材文件仍会保留。</p></div><footer><button onClick={() => setDeleteSegmentId(null)} type="button">取消</button><button className="story-retry-confirm" disabled={state.busy} onClick={() => { const id = deleteSegmentId; setDeleteSegmentId(null); void mutateStructure("delete", id); }} type="button">删除分段</button></footer></section></div>}
    </div>
  );
}

function StoryResourcePromptSheet({ port, projectId, resourceId, onClose }: { port: StoryStudioPort; projectId: string; resourceId: string; onClose(): void }) {
  const state = useStoryStudioStore();
  const project = state.projects.find((value) => value.id === projectId)!;
  const resource = [...project.characters, ...project.scenes, ...project.props]
    .find((value) => value.id === resourceId)!;
  const [prompt, setPrompt] = useState(resource.imagePrompt);
  const save = async () => {
    if (await state.updateResourcePrompt(port, resource.id, prompt)) onClose();
  };
  return <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget && !state.busy) onClose(); }}><section aria-label="编辑素材描述" aria-modal="true" className="story-sheet" role="dialog"><header><div><span>✎</span><div><h2>编辑素材描述</h2><p>{resource.name} · 保存后会取消旧确认并使依赖帧重新核对。</p></div></div><button aria-label="关闭" disabled={state.busy} onClick={onClose} type="button">×</button></header><div className="story-sheet__body"><label htmlFor="story-resource-prompt">素材描述<textarea autoFocus id="story-resource-prompt" maxLength={4_000} onChange={(event) => setPrompt(event.target.value)} rows={8} value={prompt} /></label><small className="story-field-count">{prompt.length.toLocaleString()} / 4,000</small></div><footer><button disabled={state.busy} onClick={onClose} type="button">取消</button><button className="story-primary-button" disabled={state.busy || !prompt.trim() || prompt === resource.imagePrompt} onClick={() => void save()} type="button">{state.busy ? "正在保存…" : "保存素材描述"}</button></footer></section></div>;
}

function StoryImageVersionsSheet({ port, projectId, target, onClose }: { port: StoryStudioPort; projectId: string; target: StoryImageImportTarget; onClose(): void }) {
  const state = useStoryStudioStore();
  const project = state.projects.find((value) => value.id === projectId)!;
  const resource = target.kind === "resource"
    ? [...project.characters, ...project.scenes, ...project.props].find((value) => value.id === target.resourceId) ?? null
    : null;
  const segment = target.kind === "frame"
    ? project.segments.find((value) => value.id === target.segmentId) ?? null
    : null;
  const collection = resource?.media
    ?? (target.kind === "frame" && target.frameRole === "first" ? segment?.firstFrames : segment?.lastFrames);
  if (!collection) return null;
  const title = resource?.name
    ?? (target.kind === "frame" && target.frameRole === "first" ? "分段首帧" : "分段尾帧");
  const choose = async (imageId: string) => {
    if (await state.confirmImage(port, target, imageId)) onClose();
  };
  return <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget && !state.activeMediaTarget) onClose(); }}><section aria-label="选择图片版本" aria-modal="true" className="story-sheet story-version-sheet" role="dialog"><header><div><span>▧</span><div><h2>选择图片版本</h2><p>{title} · 选择一个已保存版本作为确认图片。</p></div></div><button aria-label="关闭" disabled={state.activeMediaTarget != null} onClick={onClose} type="button">×</button></header><div className="story-version-grid">{collection.images.map((image, index) => <article key={image.id}>{image.previewUrl ? <img alt={`${title}版本 ${index + 1}`} src={image.previewUrl} /> : <div>图片 {index + 1}</div>}<button className={collection.confirmedImageId === image.id ? "is-confirmed" : ""} disabled={state.activeMediaTarget != null || collection.confirmedImageId === image.id} onClick={() => void choose(image.id)} type="button">{collection.confirmedImageId === image.id ? "已确认使用" : "确认使用此图"}</button></article>)}</div><footer><button disabled={state.activeMediaTarget != null} onClick={onClose} type="button">完成</button></footer></section></div>;
}

function StoryProjectSheet({ port, projectId, onClose }: { port: StoryStudioPort; projectId?: string; onClose(): void }) {
  const state = useStoryStudioStore();
  const project = projectId ? state.projects.find((value) => value.id === projectId) ?? null : null;
  const [title, setTitle] = useState(project?.title ?? "");
  const [description, setDescription] = useState(project?.description ?? "");
  const choices = useMemo(() => modelChoices(state.models), [state.models]);
  const [textModelId, setTextModelId] = useState(project?.models.textModelId ?? "");
  const [imageModelId, setImageModelId] = useState(project?.models.imageModelId ?? "");
  const [videoModelId, setVideoModelId] = useState(project?.models.videoModelId ?? "");
  const text = textModelId || choices.text[0]?.id || "";
  const image = imageModelId || choices.image[0]?.id || "";
  const video = videoModelId || choices.video[0]?.id || "";
  const hasUnresolvedImageJobs = project != null && [
    ...project.characters.map((value) => value.media.generationAttemptId),
    ...project.scenes.map((value) => value.media.generationAttemptId),
    ...project.props.map((value) => value.media.generationAttemptId),
    ...project.segments.flatMap((value) => [
      value.firstFrames.generationAttemptId,
      value.lastFrames.generationAttemptId,
    ]),
  ].some(Boolean);
  const hasUnresolvedVideoJobs = project?.segments.some((value) => value.attempt != null) ?? false;
  const unchanged = project != null
    && title === project.title
    && description === project.description
    && text === project.models.textModelId
    && image === project.models.imageModelId
    && video === project.models.videoModelId;
  const submit = async () => {
    if (project) {
      if (await state.updateProjectSettings(port, {
        title,
        description,
        textModelId: text,
        imageModelId: image,
        videoModelId: video,
      })) onClose();
      return;
    }
    await state.createProject(port, {
      title,
      description,
      textModelId: text,
      imageModelId: image,
      videoModelId: video,
    });
    if (!useStoryStudioStore.getState().error) onClose();
  };
  const titleId = project ? "story-settings-title" : "story-create-title";
  const descriptionId = project ? "story-settings-description" : "story-create-description";
  return <div className="story-sheet-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget && !state.busy) onClose(); }}><section aria-label={project ? "剧情设置" : "新建剧情项目"} aria-modal="true" className="story-sheet" role="dialog"><header><div><span>{project ? "⌘" : "✦"}</span><div><h2>{project ? "剧情设置" : "新建剧情项目"}</h2><p>{project ? "修改项目信息和模型组合；不会启动 AI 或产生费用。" : "模型和素材均按当前账号隔离保存在本机。"}</p></div></div><button aria-label="关闭" disabled={state.busy} onClick={onClose} type="button">×</button></header><div className="story-sheet__body"><label htmlFor={titleId}>项目名称<input autoFocus id={titleId} maxLength={120} onChange={(event) => setTitle(event.target.value)} placeholder="例如：雨夜来客" value={title} /></label><label htmlFor={descriptionId}>项目说明<textarea id={descriptionId} maxLength={4_000} onChange={(event) => setDescription(event.target.value)} placeholder="可选" value={description} /></label><ModelSelect label="文本规划模型" models={choices.text} value={text} onChange={setTextModelId} /><ModelSelect disabled={hasUnresolvedImageJobs} label="图片生成模型" models={choices.image} value={image} onChange={setImageModelId} /><ModelSelect disabled={hasUnresolvedVideoJobs} label="视频生成模型" models={choices.video} value={video} onChange={setVideoModelId} />{(hasUnresolvedImageJobs || hasUnresolvedVideoJobs) && <p className="story-settings-note">上次提交结果尚未核对，对应模型暂时不能修改。</p>}</div><footer><button disabled={state.busy} onClick={onClose} type="button">取消</button><button className="story-primary-button" disabled={!title.trim() || !text || !image || !video || state.busy || unchanged} onClick={() => void submit()} type="button">{state.busy ? (project ? "正在保存…" : "正在创建…") : (project ? "保存设置" : "创建项目")}</button></footer></section></div>;
}

function ModelSelect({ disabled = false, label, models, value, onChange }: { disabled?: boolean; label: string; models: ReturnType<typeof modelChoices>["text"]; value: string; onChange(value: string): void }) {
  const selectedUnavailable = value && !models.some((model) => model.id === value);
  return <label>{label}<select disabled={disabled} onChange={(event) => onChange(event.target.value)} value={value}>{models.length === 0 && !selectedUnavailable && <option value="">没有可用模型</option>}{selectedUnavailable && <option value={value}>原模型不可用，请重新选择</option>}{models.map((model) => <option key={model.id} value={model.id}>{model.name} · {model.modelName}</option>)}</select></label>;
}

function modelChoices(models: ReturnType<typeof useStoryStudioStore.getState>["models"]) {
  const enabled = models.filter((model) => model.enabled && model.hasApiKey);
  return {
    text: enabled.filter((model) => model.workload === "chat"),
    image: enabled.filter((model) => model.workload === "image"),
    video: enabled.filter((model) => model.workload === "video" && model.modelName.toLowerCase() === "minimax-h3"),
  };
}

function projectStage(project: ReturnType<typeof useStoryStudioStore.getState>["projects"][number]) {
  if (project.segments.some((segment) => segment.video)) return "视频制作中";
  if (project.segments.length) return `${project.segments.length} 个分段`;
  return project.source.trim() ? "等待规划" : "等待原文";
}

function segmentState(segment: ReturnType<typeof useStoryStudioStore.getState>["projects"][number]["segments"][number]) {
  if (segment.video) return "已完成";
  if (segment.attempt) return "生成中";
  if (isStorySegmentReady(segment)) return "可生成";
  if (segment.detail) return "等待首帧";
  return "等待细化";
}
