import {
  canGenerateMediaStudioVideo,
  mediaStudioVideoCanvasState,
  supportedVideoRatios,
  supportedVideoSizes,
  useMediaStudioStore,
} from "../application/mediaStudioStore";
import type { MediaStudioPort } from "../ports/MediaStudioPort";
import { Field, InlineNotice, StudioState, formatBytes } from "./MediaStudioControls";

export function VideoWorkspace({ port, onChooseHistory }: { port: MediaStudioPort; onChooseHistory(): void }) {
  return (
    <div className="media-studio__workspace media-video-workspace">
      <VideoCanvas port={port} />
      <VideoSettings onChooseHistory={onChooseHistory} port={port} />
    </div>
  );
}

function VideoCanvas({ port }: { port: MediaStudioPort }) {
  const state = useMediaStudioStore();
  const canvas = mediaStudioVideoCanvasState(state);
  const subtitle =
    canvas.kind === "progress"
      ? videoProgressText(canvas.status, canvas.percent)
      : canvas.kind === "review"
        ? "提交结果待核对"
        : canvas.kind === "failed"
          ? "生成失败"
          : canvas.kind === "result"
            ? `${canvas.item.modelName} · 已保存到本机`
            : "视频结果不会进入聊天记录";
  return (
    <section className="media-studio-card media-canvas" aria-label="视频画布">
      <header className="media-card-header">
        <div>
          <h2>视频画布</h2>
          <p>{subtitle}</p>
        </div>
        {state.isGeneratingVideo && (
          <button className="media-stop-button" onClick={() => void state.cancelVideo(port)} type="button">
            停止等待
          </button>
        )}
      </header>
      <div className="media-canvas__body media-video-canvas__body">
        {canvas.kind === "progress" ? (
          <VideoProgress
            hasHistory={state.videoHistory.length > 0}
            percent={canvas.percent}
            status={canvas.status}
          />
        ) : canvas.kind === "review" ? (
          <VideoProgress
            hasHistory={state.videoHistory.length > 0}
            message={canvas.message}
            status="submission_uncertain"
          />
        ) : canvas.kind === "failed" ? (
          <VideoProgress hasHistory={state.videoHistory.length > 0} message={canvas.message} status="failed" />
        ) : canvas.kind === "result" ? (
          <VideoResult item={canvas.item} />
        ) : state.isLoadingVideoHistory ? (
          <StudioState icon={<span className="mini-spinner" />} title="正在读取视频记录…" />
        ) : (
          <div className="media-empty-canvas media-video-empty">
            <span aria-hidden="true" className="media-empty-canvas__icon">
              ▶
            </span>
            <div>
              <h2>描述一段有运动和镜头感的画面</h2>
              <p>视频任务会在模型提供方异步生成，完成后自动下载到本机。</p>
            </div>
          </div>
        )}
      </div>
      {state.videoHistoryErrorMessage && <InlineNotice message={state.videoHistoryErrorMessage} tone="warning" />}
    </section>
  );
}

function VideoProgress({
  status,
  percent = null,
  hasHistory,
  message,
}: {
  status: "submitting" | import("../domain/mediaStudio").MediaStudioVideoJobStatus;
  percent?: number | null;
  hasHistory: boolean;
  message?: string;
}) {
  const needsAttention = status === "failed" || status === "submission_uncertain";
  return (
    <div className={`media-video-progress ${needsAttention ? "is-failed" : ""}`}>
      <span aria-hidden="true" className="media-video-progress__icon">
        {needsAttention ? "⚠" : "▶"}
      </span>
      <h2>{videoProgressText(status, percent)}</h2>
      {!needsAttention &&
        (percent == null ? (
          <span className="media-video-progress__spinner mini-spinner" />
        ) : (
          <progress max={100} value={percent} />
        ))}
      <p>{message ?? (needsAttention ? "请检查模型配置或稍后重试。" : "当前任务完成后会在这里显示新视频。")}</p>
      {hasHistory && <small>之前生成的视频仍保留在创作记录中。</small>}
    </div>
  );
}

export function VideoResult({
  item,
  compact = false,
}: {
  item: import("../domain/mediaStudio").MediaStudioVideoHistoryItem;
  compact?: boolean;
}) {
  return (
    <article className={`media-video-result ${compact ? "is-compact" : ""}`}>
      {item.previewUrl ? (
        <video controls preload="metadata" src={item.previewUrl}>
          当前系统无法播放这个视频。
        </video>
      ) : (
        <div className="media-result__unavailable">视频预览不可用</div>
      )}
      <div className="media-result__prompt">
        <span>提示词</span>
        <p>{item.prompt}</p>
      </div>
    </article>
  );
}

function VideoSettings({ port, onChooseHistory }: { port: MediaStudioPort; onChooseHistory(): void }) {
  const state = useMediaStudioStore();
  const disabled = state.isGeneratingVideo;
  const canGenerate = canGenerateMediaStudioVideo(state);
  return (
    <aside className="media-studio-card media-settings" aria-label="视频设置">
      <header className="media-settings__header">
        <h2>视频设置</h2>
        <button
          aria-label="刷新视频模型"
          disabled={state.isLoadingModels || disabled}
          onClick={() => void state.refreshModels(port)}
          title="刷新模型"
          type="button"
        >
          ↻
        </button>
      </header>
      <div className="media-settings__scroll">
        <Field label="视频模型">
          {state.isLoadingModels && state.videoModels.length === 0 ? (
            <div className="media-model-state">
              <span className="mini-spinner" />
              正在读取模型…
            </div>
          ) : state.videoModels.length === 0 ? (
            <div className="media-model-empty">
              <strong>当前没有兼容视频模型</strong>
              <span>请配置并启用 MiniMax-H3 后刷新。</span>
            </div>
          ) : (
            <div className="media-model-select">
              <span aria-hidden="true">✦</span>
              <select
                aria-label="视频模型"
                disabled={disabled}
                onChange={(event) => state.setSelectedVideoModel(event.target.value)}
                value={state.selectedVideoModelId ?? ""}
              >
                {state.videoModels.map((model) => (
                  <option key={model.id} value={model.id}>
                    {model.name} · {model.modelName}
                  </option>
                ))}
              </select>
            </div>
          )}
        </Field>

        <VideoInputImageSelector disabled={disabled} onChooseHistory={onChooseHistory} port={port} />
        <VideoAudioSelector disabled={disabled} port={port} />

        <Field label="提示词">
          <textarea
            aria-label="视频提示词"
            disabled={disabled}
            maxLength={7_000}
            onChange={(event) => state.setVideoPrompt(event.target.value)}
            placeholder="描述主体运动、镜头运动、场景变化与氛围…"
            value={state.videoPrompt}
          />
        </Field>

        <div className="media-settings__row">
          <Field label="分辨率">
            <select
              aria-label="视频分辨率"
              disabled={disabled}
              onChange={(event) => state.setVideoSize(event.target.value as typeof state.videoSize)}
              value={state.videoSize}
            >
              {supportedVideoSizes.map((size) => (
                <option key={size}>{size}</option>
              ))}
            </select>
          </Field>
          <Field label="时长">
            <select
              aria-label="视频时长"
              disabled={disabled}
              onChange={(event) => state.setVideoSeconds(Number(event.target.value))}
              value={state.videoSeconds}
            >
              {Array.from({ length: 12 }, (_, index) => index + 4).map((seconds) => (
                <option key={seconds} value={seconds}>
                  {seconds}s
                </option>
              ))}
            </select>
          </Field>
        </div>

        <Field label="画面比例">
          {state.videoInputImage ? (
            <div className="media-field-note">跟随参考图比例</div>
          ) : (
            <select
              aria-label="视频画面比例"
              disabled={disabled}
              onChange={(event) => state.setVideoRatio(event.target.value as typeof state.videoRatio)}
              value={state.videoRatio}
            >
              {supportedVideoRatios.map((ratio) => (
                <option key={ratio}>{ratio}</option>
              ))}
            </select>
          )}
        </Field>

        {state.videoInputErrorMessage && <InlineNotice message={state.videoInputErrorMessage} tone="warning" />}
        {state.videoGenerationErrorMessage && (
          <InlineNotice
            action={
              <button onClick={state.dismissVideoError} type="button">
                关闭
              </button>
            }
            message={state.videoGenerationErrorMessage}
            tone="warning"
          />
        )}
        <button
          className="media-generate-button"
          disabled={!canGenerate}
          onClick={() => void state.generateVideo(port)}
          type="button"
        >
          {state.isGeneratingVideo ? <span className="mini-spinner" /> : <span aria-hidden="true">▶</span>}
          {state.isGeneratingVideo ? "正在生成…" : state.videoInputImage ? "基于参考图生成视频" : "生成视频"}
        </button>
      </div>
    </aside>
  );
}

function VideoInputImageSelector({
  port,
  disabled,
  onChooseHistory,
}: {
  port: MediaStudioPort;
  disabled: boolean;
  onChooseHistory(): void;
}) {
  const state = useMediaStudioStore();
  const input = state.videoInputImage;
  return (
    <Field label="首帧参考图（可选）">
      <button
        className="media-history-reference-button"
        disabled={disabled || state.isImportingVideoInput || state.history.length === 0}
        onClick={onChooseHistory}
        type="button"
      >
        <span aria-hidden="true">▧</span>从创作记录选择
      </button>
      {input ? (
        <div className="media-video-input-card">
          {input.previewUrl ? <img alt="视频首帧参考图" src={input.previewUrl} /> : <span>▧</span>}
          <strong title={input.name}>{input.name}</strong>
          <button disabled={disabled} onClick={() => void state.pickVideoInputImage(port)} type="button">
            更换
          </button>
          <button
            aria-label="移除视频首帧参考图"
            disabled={disabled}
            onClick={() => void state.removeVideoInputImage(port)}
            type="button"
          >
            ×
          </button>
        </div>
      ) : (
        <button
          className="media-local-reference-button media-video-input-button"
          disabled={disabled || state.isImportingVideoInput}
          onClick={() => void state.pickVideoInputImage(port)}
          type="button"
        >
          <span aria-hidden="true">▧</span>
          <strong>添加首帧参考图</strong>
          <small>PNG、JPEG 或 WebP，最大 20 MB</small>
        </button>
      )}
      {state.isImportingVideoInput && (
        <div className="media-reference-loading">
          <span className="mini-spinner" />
          正在读取参考图…
        </div>
      )}
    </Field>
  );
}

function VideoAudioSelector({ port, disabled }: { port: MediaStudioPort; disabled: boolean }) {
  const state = useMediaStudioStore();
  const audio = state.videoReferenceAudio;
  return (
    <Field label="参考音频（可选）">
      {audio ? (
        <div className="media-video-audio-card">
          <span aria-hidden="true">◉</span>
          <strong title={audio.name}>{audio.name}</strong>
          <small>{formatBytes(audio.byteSize)}</small>
          <button disabled={disabled} onClick={() => void state.pickVideoReferenceAudio(port)} type="button">
            更换
          </button>
          <button
            aria-label="移除视频参考音频"
            disabled={disabled}
            onClick={() => void state.removeVideoReferenceAudio(port)}
            type="button"
          >
            ×
          </button>
        </div>
      ) : (
        <button
          className="media-local-reference-button media-video-audio-button"
          disabled={disabled || state.isImportingVideoAudio}
          onClick={() => void state.pickVideoReferenceAudio(port)}
          type="button"
        >
          <span aria-hidden="true">◉</span>
          <strong>添加参考音频</strong>
          <small>MP3、WAV、M4A 或 AAC，最大 20 MB</small>
        </button>
      )}
      {state.isImportingVideoAudio && (
        <div className="media-reference-loading">
          <span className="mini-spinner" />
          正在读取参考音频…
        </div>
      )}
    </Field>
  );
}

function videoProgressText(
  status: "submitting" | import("../domain/mediaStudio").MediaStudioVideoJobStatus,
  percent: number | null,
) {
  const labels: Record<typeof status, string> = {
    submitting: "提交中",
    queued: "排队中",
    in_progress: "生成中",
    unknown: "等待状态更新",
    downloading: "下载中",
    saving: "保存中",
    failed: "生成失败",
    submission_uncertain: "提交结果待核对",
    completed: "已完成",
    cancelled: "已取消",
  };
  const label = labels[status];
  return percent == null ? label : `${label} · ${Math.round(percent)}%`;
}
