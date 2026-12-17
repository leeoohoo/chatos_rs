import {
  canGenerateMediaStudioImage,
  mediaStudioAssetPreviewUrl,
  mediaStudioDisplayItems,
  supportedImageSizes,
  useMediaStudioStore,
  type MediaStudioDisplayItem,
} from "../application/mediaStudioStore";
import type { MediaStudioHistoryReference, MediaStudioPort } from "../ports/MediaStudioPort";
import {
  type ImagePreviewItem,
  type ImagePreviewRequest,
  Field,
  InlineNotice,
  StudioState,
  displayItem,
  historyReferenceForAsset,
} from "./MediaStudioControls";

export function ImageWorkspace({
  port,
  onChooseHistory,
  onPreview,
  onUseForVideo,
}: {
  port: MediaStudioPort;
  onChooseHistory(): void;
  onPreview(request: ImagePreviewRequest): void;
  onUseForVideo(reference: MediaStudioHistoryReference): void;
}) {
  return (
    <div className="media-studio__workspace">
      <CreationCanvas onPreview={onPreview} onUseForVideo={onUseForVideo} />
      <GenerationSettings onChooseHistory={onChooseHistory} port={port} />
    </div>
  );
}

function CreationCanvas({
  onPreview,
  onUseForVideo,
}: {
  onPreview(request: ImagePreviewRequest): void;
  onUseForVideo(reference: MediaStudioHistoryReference): void;
}) {
  const state = useMediaStudioStore();
  const items = mediaStudioDisplayItems(state);
  const latest = items[0];
  const item = latest ? displayItem(latest) : null;

  return (
    <section className="media-studio-card media-canvas" aria-label="创作画布">
      <header className="media-card-header">
        <div>
          <h2>创作画布</h2>
          <p>{item ? `${item.modelName} · ${item.images.length} 张图片` : "结果会显示在这里，不会进入聊天记录"}</p>
        </div>
        {state.isGenerating ? (
          <span className="media-status-pill media-status-pill--working">
            <span className="mini-spinner" />
            正在生成
          </span>
        ) : item ? (
          <span className="media-status-pill media-status-pill--done">
            <span>●</span>已完成
          </span>
        ) : null}
      </header>
      <div className="media-canvas__body">
        {state.isLoadingHistory && !item ? (
          <StudioState icon={<span className="mini-spinner" />} title="正在读取创作记录…" />
        ) : item ? (
          <ResultItem item={latest!} onPreview={onPreview} onUseForVideo={onUseForVideo} />
        ) : (
          <EmptyCanvas />
        )}
      </div>
      {state.historyErrorMessage && <InlineNotice message={state.historyErrorMessage} tone="warning" />}
    </section>
  );
}

function EmptyCanvas() {
  const setPrompt = useMediaStudioStore((state) => state.setPrompt);
  const hasReference = useMediaStudioStore((state) => state.references.length > 0);
  const suggestions = [
    ["电影感人像", "电影感人像摄影，柔和侧光，细腻肤质，浅景深，真实自然"],
    ["产品海报", "极简产品广告海报，干净背景，工作室灯光，高级材质与留白"],
    ["概念场景", "宏大的未来城市概念场景，黄昏薄雾，电影级构图，丰富空间层次"],
  ] as const;
  return (
    <div className="media-empty-canvas">
      <span aria-hidden="true" className="media-empty-canvas__icon">
        ▧
      </span>
      <div>
        <h2>描述你想看到的画面</h2>
        <p>
          {hasReference
            ? "参考图已经添加。请在右侧描述希望保留、修改或重新设计的内容。"
            : "从一个清晰的主体、场景或风格开始，也可以添加参考图进行图生图。"}
        </p>
      </div>
      <div className="media-suggestions">
        {suggestions.map(([title, prompt]) => (
          <button key={title} onClick={() => setPrompt(prompt)} type="button">
            {title}
          </button>
        ))}
      </div>
    </div>
  );
}

export function ResultItem({
  item,
  onPreview,
  onUseForVideo,
  compact = false,
}: {
  item: MediaStudioDisplayItem;
  onPreview(request: ImagePreviewRequest): void;
  onUseForVideo(reference: MediaStudioHistoryReference): void;
  compact?: boolean;
}) {
  const value = displayItem(item);
  const previewItems = value.images.flatMap((asset, index) => {
    const url = mediaStudioAssetPreviewUrl(asset);
    if (!url) return [];
    return [
      {
        url,
        alt: `${(asset.revisedPrompt ?? value.prompt) || "生成图片"} ${index + 1}`,
        historyReference: historyReferenceForAsset(item, asset),
      } satisfies ImagePreviewItem,
    ];
  });
  return (
    <article className={`media-result ${compact ? "media-result--compact" : ""}`}>
      <div className="media-result__images">
        {value.images.map((asset, index) => {
          const url = mediaStudioAssetPreviewUrl(asset);
          const alt = `${(asset.revisedPrompt ?? value.prompt) || "生成图片"} ${index + 1}`;
          const reference = historyReferenceForAsset(item, asset);
          const previewIndex = previewItems.findIndex(
            (candidate) => candidate.url === url && candidate.alt === alt,
          );
          return url ? (
            <div className="media-result__image" key={asset.id}>
              <button
                aria-label={`预览 ${alt}`}
                onClick={() => onPreview({ items: previewItems, selectedIndex: previewIndex })}
                type="button"
              >
                <img alt={alt} loading="lazy" src={url} />
                <span aria-hidden="true">⌕</span>
              </button>
              <button
                className="media-result__video-action"
                disabled={reference == null}
                onClick={() => {
                  if (reference) onUseForVideo(reference);
                }}
                title={reference == null ? "图片尚未保存到创作记录，不能安全设为视频首帧" : undefined}
                type="button"
              >
                ▧ 用作视频首帧
              </button>
            </div>
          ) : (
            <div className="media-result__unavailable" key={asset.id}>
              图片预览不可用
            </div>
          );
        })}
      </div>
      <div className="media-result__prompt">
        <span>提示词</span>
        <p>{value.prompt}</p>
      </div>
      {item.source === "generatedWithoutPersistence" && (
        <div className="media-result__unsaved">仅保留在当前页面，尚未写入本机创作记录</div>
      )}
    </article>
  );
}

function GenerationSettings({ port, onChooseHistory }: { port: MediaStudioPort; onChooseHistory(): void }) {
  const state = useMediaStudioStore();
  const canGenerate = canGenerateMediaStudioImage(state);

  return (
    <aside className="media-studio-card media-settings" aria-label="生成设置">
      <header className="media-settings__header">
        <h2>生成设置</h2>
        <button
          aria-label="刷新模型"
          disabled={state.isLoadingModels || state.isGenerating}
          onClick={() => void state.refreshModels(port)}
          title="刷新模型"
          type="button"
        >
          ↻
        </button>
      </header>
      <div className="media-settings__scroll">
        <Field label="模型">
          {state.isLoadingModels && state.imageModels.length === 0 ? (
            <div className="media-model-state">
              <span className="mini-spinner" />
              正在读取模型…
            </div>
          ) : state.imageModels.length === 0 ? (
            <div className="media-model-empty">
              <strong>没有可用模型</strong>
              <span>{state.modelsErrorMessage ?? "请先配置一个全局启用且具有 API 密钥的模型。"}</span>
            </div>
          ) : (
            <div className="media-model-select">
              <span aria-hidden="true">✦</span>
              <select
                aria-label="图片模型"
                disabled={state.isGenerating}
                onChange={(event) => state.setSelectedModel(event.target.value)}
                value={state.selectedModelId ?? ""}
              >
                {state.imageModels.map((model) => (
                  <option key={model.id} value={model.id}>
                    {model.name} · {model.modelName}
                  </option>
                ))}
              </select>
            </div>
          )}
        </Field>

        <ReferenceSelector onChooseHistory={onChooseHistory} port={port} />

        <Field label="提示词">
          <textarea
            aria-label="提示词"
            disabled={state.isGenerating}
            maxLength={100_000}
            onChange={(event) => state.setPrompt(event.target.value)}
            placeholder="描述主体、场景、光线、构图与风格…"
            value={state.prompt}
          />
        </Field>

        <div className="media-settings__row">
          <Field label="尺寸">
            <select
              aria-label="图片尺寸"
              disabled={state.isGenerating}
              onChange={(event) => state.setSize(event.target.value)}
              value={state.size}
            >
              {supportedImageSizes.map((size) => (
                <option key={size} value={size}>
                  {size === "auto" ? "自动" : size.replace("x", " × ")}
                </option>
              ))}
            </select>
          </Field>
          <Field label="数量">
            <div className="media-count-stepper">
              <button
                aria-label="减少图片数量"
                disabled={state.isGenerating || state.count <= 1}
                onClick={() => state.setCount(state.count - 1)}
                type="button"
              >
                −
              </button>
              <output aria-label="图片数量">{state.count}</output>
              <button
                aria-label="增加图片数量"
                disabled={state.isGenerating || state.count >= 4}
                onClick={() => state.setCount(state.count + 1)}
                type="button"
              >
                ＋
              </button>
            </div>
          </Field>
        </div>

        {state.modelsErrorMessage && state.imageModels.length > 0 && (
          <InlineNotice message={state.modelsErrorMessage} tone="warning" />
        )}
        {state.generationErrorMessage && (
          <InlineNotice
            action={
              <button onClick={state.dismissGenerationError} type="button">
                关闭
              </button>
            }
            message={state.generationErrorMessage}
            tone="warning"
          />
        )}
        <button
          className="media-generate-button"
          disabled={!canGenerate}
          onClick={() => void state.generate(port)}
          type="button"
        >
          {state.isGenerating ? <span className="mini-spinner" /> : <span aria-hidden="true">✦</span>}
          {state.isGenerating ? "正在生成…" : state.references.length > 0 ? "基于参考图生成" : "生成图片"}
        </button>
      </div>
    </aside>
  );
}

function ReferenceSelector({ port, onChooseHistory }: { port: MediaStudioPort; onChooseHistory(): void }) {
  const state = useMediaStudioStore();
  const disabled = state.isGenerating || state.isImportingReferences;
  return (
    <Field
      label="参考图（可多选）"
      trailing={
        state.references.length > 0 ? (
          <span className="media-reference-count">{state.references.length} / 8</span>
        ) : null
      }
    >
      <button
        className="media-history-reference-button"
        disabled={disabled || state.references.length >= 8 || state.history.length === 0}
        onClick={onChooseHistory}
        type="button"
      >
        <span aria-hidden="true">▧</span>从生成记录选择多张
      </button>
      {state.references.length > 0 ? (
        <div className="media-reference-panel">
          <div className="media-reference-grid">
            {state.references.map((reference, index) => (
              <div className="media-reference-card" key={reference.id}>
                {reference.previewUrl ? (
                  <img alt={`参考图 ${index + 1}`} src={reference.previewUrl} />
                ) : (
                  <span aria-hidden="true">▧</span>
                )}
                <button
                  aria-label={`移除参考图 ${index + 1}`}
                  disabled={disabled}
                  onClick={() => void state.removeReference(port, reference.id)}
                  type="button"
                >
                  ×
                </button>
                <small>
                  #{index + 1} · {reference.name}
                </small>
              </div>
            ))}
          </div>
          <button
            className="media-add-more"
            disabled={disabled || state.references.length >= 8}
            onClick={() => void state.pickReferences(port)}
            type="button"
          >
            ＋ 继续添加
          </button>
        </div>
      ) : (
        <button
          className="media-local-reference-button"
          disabled={disabled}
          onClick={() => void state.pickReferences(port)}
          type="button"
        >
          <span aria-hidden="true">▧</span>
          <strong>添加一张或多张参考图</strong>
          <small>最多 8 张；每张最大 20 MB</small>
        </button>
      )}
      {state.isImportingReferences && (
        <div className="media-reference-loading">
          <span className="mini-spinner" />
          正在读取参考图…
        </div>
      )}
      {state.referenceErrorMessages.map((message, index) => (
        <InlineNotice key={`${message}-${index}`} message={message} tone="warning" />
      ))}
    </Field>
  );
}
