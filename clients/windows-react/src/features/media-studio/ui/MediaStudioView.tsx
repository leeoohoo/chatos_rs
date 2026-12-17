import { lazy, Suspense, useEffect, useMemo, useState } from "react";
import { mediaStudioDisplayItems, useMediaStudioStore } from "../application/mediaStudioStore";
import type { MediaStudioHistoryItem } from "../domain/mediaStudio";
import type { MediaStudioHistoryReference, MediaStudioPort } from "../ports/MediaStudioPort";
import type { StoryStudioPort } from "../../story-studio/ports/StoryStudioPort";
import { MediaWorkflowWorkspace } from "./MediaWorkflowWorkspace";
import "./mediaStudio.css";
import { VideoWorkspace, VideoResult } from "./VideoWorkspace";
import { ImageWorkspace, ResultItem } from "./ImageWorkspace";
import {
  type StudioSection,
  type ImagePreviewItem,
  type ImagePreviewRequest,
  InlineNotice,
  StudioState,
  displayItem,
  formatDate,
  useDismissOnEscape,
} from "./MediaStudioControls";

const StoryStudioView = lazy(async () => {
  const module = await import("../../story-studio/ui/StoryStudioView");
  return { default: module.StoryStudioView };
});

interface MediaStudioViewProps {
  ownerUserId: string;
  port: MediaStudioPort;
  storyPort?: StoryStudioPort;
}

export function MediaStudioView({ ownerUserId, port, storyPort }: MediaStudioViewProps) {
  const store = useMediaStudioStore();
  const [section, setSection] = useState<StudioSection>("image");
  const [historyPicker, setHistoryPicker] = useState<"image" | "video" | null>(null);
  const [preview, setPreview] = useState<ImagePreviewRequest | null>(null);

  const useAsVideoFirstFrame = (reference: MediaStudioHistoryReference) => {
    setPreview(null);
    setSection("video");
    void store.addHistoryVideoInput(port, reference);
  };

  useEffect(() => {
    void store.activate(port, ownerUserId);
    return () => store.deactivate(port);
  }, [ownerUserId, port, store.activate, store.deactivate]);

  return (
    <section className="media-studio" aria-label="AI 创作">
      <StudioHeader section={section} storyAvailable={storyPort != null} onSelect={setSection} />
      {section === "image" ? (
        <ImageWorkspace
          onChooseHistory={() => setHistoryPicker("image")}
          onPreview={setPreview}
          onUseForVideo={useAsVideoFirstFrame}
          port={port}
        />
      ) : section === "workflow" ? (
        <MediaWorkflowWorkspace ownerUserId={ownerUserId} port={port} />
      ) : section === "video" ? (
        <VideoWorkspace onChooseHistory={() => setHistoryPicker("video")} port={port} />
      ) : section === "story" ? (
        storyPort ? (
          <Suspense fallback={<div className="workspace-loading"><span className="mini-spinner" />正在载入剧情创作…</div>}>
            <StoryStudioView mediaPort={port} ownerUserId={ownerUserId} port={storyPort} />
          </Suspense>
        ) : null
      ) : (
        <HistoryWorkspace
          onPreview={setPreview}
          onUseForVideo={useAsVideoFirstFrame}
          port={port}
        />
      )}
      {historyPicker && (
        <HistoryReferencePicker
          currentCount={historyPicker === "image" ? store.references.length : 0}
          history={store.history}
          maximumCount={historyPicker === "image" ? 8 : 1}
          mode={historyPicker}
          onDismiss={() => setHistoryPicker(null)}
          onSelect={(assets) => {
            const mode = historyPicker;
            setHistoryPicker(null);
            if (mode === "image") void store.addHistoryReferences(port, assets);
            else if (assets[0]) void store.addHistoryVideoInput(port, assets[0]);
          }}
        />
      )}
      {preview && (
        <ImagePreview
          items={preview.items}
          selectedIndex={preview.selectedIndex}
          onDismiss={() => setPreview(null)}
          onUseForVideo={useAsVideoFirstFrame}
        />
      )}
    </section>
  );
}

function StudioHeader({
  section,
  storyAvailable,
  onSelect,
}: {
  section: StudioSection;
  storyAvailable: boolean;
  onSelect(section: StudioSection): void;
}) {
  return (
    <header className="media-studio__header">
      <div className="media-studio__identity">
        <span aria-hidden="true" className="media-studio__mark">✦</span>
        <span><strong>AI 创作</strong><small>独立于聊天的图片与视频工作台</small></span>
      </div>
      <div className="media-studio__segments" aria-label="创作类型" role="group">
        <button
          aria-pressed={section === "workflow"}
          className={section === "workflow" ? "is-active" : ""}
          onClick={() => onSelect("workflow")}
          type="button"
        ><span aria-hidden="true">⋈</span>工作流</button>
        <button
          aria-pressed={section === "image"}
          className={section === "image" ? "is-active" : ""}
          onClick={() => onSelect("image")}
          type="button"
        ><span aria-hidden="true">▧</span>图片</button>
        <button
          aria-pressed={section === "video"}
          className={section === "video" ? "is-active" : ""}
          onClick={() => onSelect("video")}
          type="button"
        >
          <span aria-hidden="true">▶</span>视频
        </button>
        <button
          aria-pressed={section === "story"}
          className={section === "story" ? "is-active" : ""}
          disabled={!storyAvailable}
          onClick={() => onSelect("story")}
          title={storyAvailable ? undefined : "剧情模式不可用"}
          type="button"
        >
          <span aria-hidden="true">▤</span>剧情模式
        </button>
        <button
          aria-pressed={section === "history"}
          className={section === "history" ? "is-active" : ""}
          onClick={() => onSelect("history")}
          type="button"
        ><span aria-hidden="true">◷</span>记录</button>
      </div>
    </header>
  );
}

function HistoryWorkspace({
  port,
  onPreview,
  onUseForVideo,
}: {
  port: MediaStudioPort;
  onPreview(request: ImagePreviewRequest): void;
  onUseForVideo(reference: MediaStudioHistoryReference): void;
}) {
  const state = useMediaStudioStore();
  const items = mediaStudioDisplayItems(state);
  const isLoading = state.isLoadingHistory || state.isLoadingVideoHistory;
  const isEmpty = items.length === 0 && state.videoHistory.length === 0;
  return (
    <div className="media-history-workspace">
      <header>
        <div><h2>创作记录</h2><p>当前账号保存在本机的图片和视频，以及本次尚未保存的图片结果。</p></div>
        <button
          disabled={isLoading}
          onClick={() => void Promise.all([state.refreshHistory(port), state.refreshVideoHistory(port)])}
          type="button"
        >
          {isLoading ? <span className="mini-spinner" /> : "↻"} 刷新
        </button>
      </header>
      {state.historyErrorMessage && <InlineNotice message={state.historyErrorMessage} tone="warning" />}
      {state.videoHistoryErrorMessage && <InlineNotice message={state.videoHistoryErrorMessage} tone="warning" />}
      {isEmpty && isLoading ? (
        <StudioState icon={<span className="mini-spinner" />} title="正在读取创作记录…" />
      ) : isEmpty ? (
        <StudioState icon="◷" title="还没有创作记录" description="生成的图片和视频会按账号保存在本机。" />
      ) : (
        <div className="media-history-list">
          {state.videoHistory.length > 0 && (
            <section className="media-history-group" aria-label="视频记录">
              <header><div><h3>视频</h3><p>异步生成完成并保存到本机的视频</p></div><span>{state.videoHistory.length} 个</span></header>
              <div className="media-video-history-grid">
                {state.videoHistory.map((item) => (
                  <section className="media-history-entry media-video-history-entry" key={item.id}>
                    <header><div><strong>{item.modelName}</strong><small>{formatDate(item.createdAtUnixMs)}</small></div><span>视频</span></header>
                    <VideoResult compact item={item} />
                  </section>
                ))}
              </div>
              {state.videoHistoryCursor && (
                <button
                  className="media-load-more"
                  disabled={state.isLoadingOlderVideoHistory}
                  onClick={() => void state.loadOlderVideoHistory(port)}
                  type="button"
                >{state.isLoadingOlderVideoHistory ? <><span className="mini-spinner" />正在读取…</> : "载入更早的视频"}</button>
              )}
            </section>
          )}
          {items.length > 0 && <div className="media-history-group__heading"><div><h3>图片</h3><p>生成图片与当前页面的临时结果</p></div><span>{items.length} 项</span></div>}
          {items.map((item) => {
            const value = displayItem(item);
            return (
              <section className="media-history-entry" key={`${item.source}-${value.id}`}>
                <header><div><strong>{value.modelName}</strong><small>{formatDate(value.createdAtUnixMs)}</small></div><span>{value.images.length} 张</span></header>
                <ResultItem compact item={item} onPreview={onPreview} onUseForVideo={onUseForVideo} />
              </section>
            );
          })}
          {state.historyCursor && (
            <button
              className="media-load-more"
              disabled={state.isLoadingOlderHistory}
              onClick={() => void state.loadOlderHistory(port)}
              type="button"
            >{state.isLoadingOlderHistory ? <><span className="mini-spinner" />正在读取…</> : "载入更早的记录"}</button>
          )}
        </div>
      )}
    </div>
  );
}

function HistoryReferencePicker({
  history,
  currentCount,
  maximumCount,
  mode,
  onDismiss,
  onSelect,
}: {
  history: MediaStudioHistoryItem[];
  currentCount: number;
  maximumCount: number;
  mode: "image" | "video";
  onDismiss(): void;
  onSelect(assets: Array<{ recordId: string; contentToken: string }>): void;
}) {
  useDismissOnEscape(onDismiss);
  const [selected, setSelected] = useState<string[]>([]);
  const maximum = Math.max(0, maximumCount - currentCount);
  const assets = useMemo(() => history.flatMap((item) => item.images.map((asset) => ({
    key: `${item.id}:${asset.contentToken}`,
    recordId: item.id,
    contentToken: asset.contentToken,
    previewUrl: asset.previewUrl,
    prompt: item.prompt,
  }))), [history]);
  return (
    <div className="media-sheet-backdrop" onMouseDown={(event) => { if (event.target === event.currentTarget) onDismiss(); }}>
      <section aria-label="从生成记录选择参考图" aria-modal="true" className="media-reference-sheet" role="dialog">
        <header>
          <div><h2>{mode === "video" ? "选择视频首帧" : "从生成记录选择"}</h2><p>最多还可以选择 {maximum} 张图片。</p></div>
          <button aria-label="关闭参考图选择" autoFocus onClick={onDismiss} type="button">×</button>
        </header>
        <div className="media-reference-sheet__grid">
          {assets.map((asset) => {
            const active = selected.includes(asset.key);
            return (
              <button
                aria-pressed={active}
                className={active ? "is-selected" : ""}
                disabled={!asset.previewUrl || (!active && selected.length >= maximum)}
                key={asset.key}
                onClick={() => setSelected((current) => active
                  ? current.filter((key) => key !== asset.key)
                  : [...current, asset.key])}
                type="button"
              >
                {asset.previewUrl ? <img alt={asset.prompt || "生成图片"} src={asset.previewUrl} /> : <span>预览不可用</span>}
                <i aria-hidden="true">{active ? "✓" : ""}</i>
              </button>
            );
          })}
        </div>
        <footer>
          <span>已选择 {selected.length} / {maximum}</span>
          <button className="is-secondary" onClick={onDismiss} type="button">取消</button>
          <button
            disabled={selected.length === 0}
            onClick={() => onSelect(assets.filter((asset) => selected.includes(asset.key)).map((asset) => ({
              recordId: asset.recordId,
              contentToken: asset.contentToken,
            })))}
            type="button"
          >{mode === "video" ? "设为首帧" : "添加参考图"}</button>
        </footer>
      </section>
    </div>
  );
}

function ImagePreview({
  items,
  selectedIndex,
  onDismiss,
  onUseForVideo,
}: {
  items: ImagePreviewItem[];
  selectedIndex: number;
  onDismiss(): void;
  onUseForVideo(reference: MediaStudioHistoryReference): void;
}) {
  const [index, setIndex] = useState(Math.min(Math.max(0, selectedIndex), Math.max(0, items.length - 1)));
  const [scale, setScale] = useState<number | null>(null);
  const [imageSize, setImageSize] = useState<{ width: number; height: number } | null>(null);
  const current = items[index];
  useDismissOnEscape(onDismiss);
  useEffect(() => {
    setScale(null);
    setImageSize(null);
  }, [index]);
  if (!current) return null;
  const percentage = scale == null ? "适应" : `${Math.round(scale * 100)}%`;
  return (
    <div className="media-preview-backdrop" onMouseDown={(event) => { if (event.target === event.currentTarget) onDismiss(); }}>
      <section aria-label="图片预览" aria-modal="true" className="media-preview" role="dialog">
        <header>
          <strong>图片预览</strong>
          {items.length > 1 && <>
            <button aria-label="上一张图片" disabled={index === 0} onClick={() => setIndex((value) => value - 1)} type="button">‹</button>
            <span>{index + 1} / {items.length}</span>
            <button aria-label="下一张图片" disabled={index + 1 >= items.length} onClick={() => setIndex((value) => value + 1)} type="button">›</button>
          </>}
          <span className="media-preview__spacer" />
          <button
            disabled={current.historyReference == null}
            onClick={() => { if (current.historyReference) onUseForVideo(current.historyReference); }}
            title={current.historyReference == null ? "图片尚未保存到创作记录" : undefined}
            type="button"
          >▧ 用作视频首帧</button>
          <button aria-label="关闭图片预览" autoFocus onClick={onDismiss} type="button">×</button>
        </header>
        <div className="media-preview__viewport">
          <img
            alt={current.alt}
            onLoad={(event) => setImageSize({ width: event.currentTarget.naturalWidth, height: event.currentTarget.naturalHeight })}
            src={current.url}
            style={scale == null || imageSize == null ? undefined : {
              height: `${imageSize.height * scale}px`,
              maxHeight: "none",
              maxWidth: "none",
              width: `${imageSize.width * scale}px`,
            }}
          />
        </div>
        <footer>
          <span>{imageSize ? `${imageSize.width} × ${imageSize.height}` : "正在读取尺寸…"}</span>
          <span className="media-preview__spacer" />
          <button aria-label="缩小图片" onClick={() => setScale((value) => Math.max(.05, (value ?? 1) / 1.25))} type="button">−</button>
          <span>{percentage}</span>
          <button aria-label="放大图片" onClick={() => setScale((value) => Math.min(8, (value ?? 1) * 1.25))} type="button">＋</button>
          <button onClick={() => setScale(1)} type="button">100%</button>
          <button onClick={() => setScale(null)} type="button">适应窗口</button>
        </footer>
      </section>
    </div>
  );
}
