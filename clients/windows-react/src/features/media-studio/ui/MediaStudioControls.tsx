import { useEffect, type ReactNode } from "react";
import { type MediaStudioDisplayItem } from "../application/mediaStudioStore";
import type { MediaStudioGeneratedAsset, MediaStudioHistoryAsset } from "../domain/mediaStudio";
import type { MediaStudioHistoryReference } from "../ports/MediaStudioPort";

export type StudioSection = "workflow" | "image" | "video" | "story" | "history";

export interface ImagePreviewItem {
  url: string;
  alt: string;
  historyReference: MediaStudioHistoryReference | null;
}

export interface ImagePreviewRequest {
  items: ImagePreviewItem[];
  selectedIndex: number;
}

export function Field({ label, trailing, children }: { label: string; trailing?: ReactNode; children: ReactNode }) {
  return (
    <div className="media-field">
      <div className="media-field__label">
        <span>{label}</span>
        {trailing}
      </div>
      {children}
    </div>
  );
}

export function InlineNotice({ message, tone, action }: { message: string; tone: "warning"; action?: ReactNode }) {
  return (
    <div className={`media-inline-notice media-inline-notice--${tone}`} role="status">
      <span aria-hidden="true">⚠</span>
      <p>{message}</p>
      {action}
    </div>
  );
}

export function StudioState({
  icon,
  title,
  description,
}: {
  icon: ReactNode;
  title: string;
  description?: string;
}) {
  return (
    <div className="media-studio-state">
      <span aria-hidden="true">{icon}</span>
      <h2>{title}</h2>
      {description && <p>{description}</p>}
    </div>
  );
}

export function displayItem(item: MediaStudioDisplayItem): {
  id: string;
  prompt: string;
  modelName: string;
  createdAtUnixMs: number;
  images: Array<MediaStudioHistoryAsset | MediaStudioGeneratedAsset>;
} {
  return item.source === "history" ? item.item : item;
}

export function historyReferenceForAsset(
  item: MediaStudioDisplayItem,
  asset: MediaStudioHistoryAsset | MediaStudioGeneratedAsset,
): MediaStudioHistoryReference | null {
  if (item.source !== "history" || !("contentToken" in asset)) return null;
  return { recordId: item.item.id, contentToken: asset.contentToken };
}

export function formatDate(value: number) {
  return new Intl.DateTimeFormat("zh-CN", {
    year: "numeric",
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  }).format(new Date(value));
}

export function formatBytes(value: number) {
  if (value < 1_024) return `${value} B`;
  if (value < 1_024 * 1_024) return `${Math.round(value / 1_024)} KB`;
  return `${(value / (1_024 * 1_024)).toFixed(1)} MB`;
}

export function useDismissOnEscape(onDismiss: () => void) {
  useEffect(() => {
    const dismiss = (event: KeyboardEvent) => {
      if (event.key === "Escape") onDismiss();
    };
    window.addEventListener("keydown", dismiss);
    return () => window.removeEventListener("keydown", dismiss);
  }, [onDismiss]);
}
