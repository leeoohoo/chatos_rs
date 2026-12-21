import { useCallback, useEffect, useRef, useState, type CSSProperties, type PointerEvent } from "react";
import {
  clampPoint, drawAnnotations, renderScreenshot, selectionBetween,
  type Annotation, type DrawingTool, type Point, type Screenshot, type Selection,
} from "../domain/screenshot";
import type { ScreenshotPort } from "../ports/ScreenshotPort";
import "./screenshot.css";

const TOOLS: { id: DrawingTool; label: string; symbol: string }[] = [
  { id: "pen", label: "画笔", symbol: "✎" },
  { id: "rectangle", label: "矩形", symbol: "□" },
  { id: "arrow", label: "箭头", symbol: "↗" },
  { id: "text", label: "文字", symbol: "T" },
];
const COLORS = ["#ff453a", "#ffcc00", "#30d158", "#0a84ff", "#ffffff", "#1d1d1f"];
type Drag = { start: Point; pointerId: number; annotation: Annotation | null };
type TextDraft = { point: Point; value: string; color: string; width: number };

export function ScreenshotSurface({ port, captureId }: { port: ScreenshotPort; captureId: string }) {
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const drag = useRef<Drag | null>(null);
  const [capture, setCapture] = useState<Screenshot | null>(null);
  const [image, setImage] = useState<HTMLImageElement | null>(null);
  const [selection, setSelection] = useState<Selection | null>(null);
  const [annotations, setAnnotations] = useState<Annotation[]>([]);
  const [preview, setPreview] = useState<Annotation | null>(null);
  const [dragging, setDragging] = useState(false);
  const [tool, setTool] = useState<DrawingTool>("pen");
  const [color, setColor] = useState(COLORS[0]);
  const [width, setWidth] = useState(3);
  const [textDraft, setTextDraft] = useState<TextDraft | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [viewport, setViewport] = useState({ width: window.innerWidth, height: window.innerHeight });

  useEffect(() => {
    let active = true;
    const loadedImage = new Image();
    void port.load(captureId).then((value) => {
      if (!active) return;
      setCapture(value);
      loadedImage.onload = () => { if (active) setImage(loadedImage); };
      loadedImage.onerror = () => { if (active) setError("无法加载截图，请取消后重新截屏。"); };
      loadedImage.src = value.imageUrl;
    }).catch((reason: unknown) => { if (active) setError(String(reason)); });
    return () => { active = false; loadedImage.onload = null; loadedImage.onerror = null; };
  }, [captureId, port]);

  useEffect(() => {
    const resize = () => setViewport({ width: window.innerWidth, height: window.innerHeight });
    window.addEventListener("resize", resize);
    return () => window.removeEventListener("resize", resize);
  }, []);

  useEffect(() => {
    const canvas = canvasRef.current;
    if (!canvas || !image || !capture) return;
    canvas.width = capture.width;
    canvas.height = capture.height;
    const context = canvas.getContext("2d");
    if (!context) { setError("无法绘制截图，请取消后重新截屏。"); return; }
    context.drawImage(image, 0, 0);
    context.fillStyle = "rgba(0, 0, 0, 0.48)";
    if (!selection) {
      context.fillRect(0, 0, capture.width, capture.height);
      return;
    }
    context.fillRect(0, 0, capture.width, selection.y);
    context.fillRect(0, selection.y + selection.height, capture.width, capture.height - selection.y - selection.height);
    context.fillRect(0, selection.y, selection.x, selection.height);
    context.fillRect(selection.x + selection.width, selection.y, capture.width - selection.x - selection.width, selection.height);
    context.save();
    context.beginPath();
    context.rect(selection.x, selection.y, selection.width, selection.height);
    context.clip();
    drawAnnotations(context, preview ? [...annotations, preview] : annotations);
    context.restore();
    context.strokeStyle = "#ffffff";
    context.lineWidth = capture.width / viewport.width;
    context.strokeRect(selection.x, selection.y, selection.width, selection.height);
  }, [annotations, capture, image, preview, selection, viewport.width]);

  const commitText = useCallback(() => {
    if (textDraft?.value.trim()) {
      setAnnotations((current) => [...current, {
        tool: "text", color: textDraft.color, width: textDraft.width,
        points: [textDraft.point], text: textDraft.value.trim(),
      }]);
    }
    setTextDraft(null);
  }, [textDraft]);

  const close = useCallback(async () => {
    try { await port.close(captureId); } catch (reason) { setError(String(reason)); }
  }, [captureId, port]);

  const finish = useCallback(async (destination: "clipboard" | "file") => {
    if (!image || !selection || busy || drag.current) return;
    setBusy(true);
    setError("");
    try {
      const output = [...annotations];
      if (textDraft?.value.trim()) output.push({ tool: "text", color: textDraft.color, width: textDraft.width, points: [textDraft.point], text: textDraft.value.trim() });
      const imageUrl = renderScreenshot(image, selection, output);
      if (await port.export(captureId, imageUrl, destination)) await port.close(captureId);
    } catch (reason) { setError(String(reason)); }
    finally { setBusy(false); }
  }, [annotations, busy, captureId, image, port, selection, textDraft]);

  useEffect(() => {
    const keyDown = (event: KeyboardEvent) => {
      if (busy) return;
      if (textDraft) {
        if (event.key === "Escape") { event.preventDefault(); setTextDraft(null); }
        return;
      }
      if (event.key === "Escape") { event.preventDefault(); void close(); }
      if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "z") {
        event.preventDefault(); setAnnotations((current) => current.slice(0, -1));
      }
      if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "s") { event.preventDefault(); void finish("file"); }
      if (((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "c") || event.key === "Enter") {
        event.preventDefault(); void finish("clipboard");
      }
    };
    window.addEventListener("keydown", keyDown);
    return () => window.removeEventListener("keydown", keyDown);
  }, [busy, close, finish, textDraft]);

  function pointFromEvent(event: PointerEvent<HTMLCanvasElement>): Point {
    const bounds = event.currentTarget.getBoundingClientRect();
    return clampPoint({ x: (event.clientX - bounds.left) * (capture?.width ?? 1) / bounds.width,
      y: (event.clientY - bounds.top) * (capture?.height ?? 1) / bounds.height },
    { x: 0, y: 0, width: capture?.width ?? 1, height: capture?.height ?? 1 });
  }

  function pointerDown(event: PointerEvent<HTMLCanvasElement>) {
    if (!capture || !image || busy || event.button !== 0) return;
    if (textDraft) { commitText(); return; }
    const point = pointFromEvent(event);
    if (selection) {
      const inside = clampPoint(point, selection);
      if (inside.x !== point.x || inside.y !== point.y) return;
      if (tool === "text") {
        // Keep the canvas's default pointer focus from immediately blurring the new text field.
        event.preventDefault();
        setTextDraft({ point, value: "", color, width: width * capture.width / viewport.width });
        return;
      }
    }
    const annotation: Annotation | null = selection
      ? { tool, color, width: width * capture.width / viewport.width, points: [point] } : null;
    drag.current = { start: point, pointerId: event.pointerId, annotation };
    setDragging(true);
    event.currentTarget.setPointerCapture(event.pointerId);
    setPreview(annotation);
  }

  function pointerMove(event: PointerEvent<HTMLCanvasElement>) {
    const current = drag.current;
    if (!current || current.pointerId !== event.pointerId) return;
    const point = pointFromEvent(event);
    if (!current.annotation) { setSelection(selectionBetween(current.start, point)); return; }
    if (!selection) return;
    const end = clampPoint(point, selection);
    current.annotation = { ...current.annotation,
      points: current.annotation.tool === "pen" ? [...current.annotation.points, end] : [current.start, end] };
    setPreview(current.annotation);
  }

  function pointerUp(event: PointerEvent<HTMLCanvasElement>) {
    const current = drag.current;
    if (!current || current.pointerId !== event.pointerId) return;
    pointerMove(event);
    const annotation = current.annotation;
    if (annotation) setAnnotations((items) => [...items, annotation]);
    else {
      const area = selectionBetween(current.start, pointFromEvent(event));
      setSelection(area.width >= 2 && area.height >= 2 ? area : null);
    }
    drag.current = null;
    setDragging(false);
    setPreview(null);
    event.currentTarget.releasePointerCapture(event.pointerId);
  }

  const scaleX = viewport.width / (capture?.width ?? 1);
  const scaleY = viewport.height / (capture?.height ?? 1);
  const selectionBottom = selection ? (selection.y + selection.height) * scaleY : 0;
  const toolbarTop = selection
    ? selectionBottom < viewport.height - 86 ? selectionBottom + 14 : Math.max(16, selection.y * scaleY - 74)
    : 18;

  return (
    <main aria-label="截图与标注" className={`screenshot-editor${busy ? " is-busy" : ""}`}>
      <canvas aria-label="拖动框选截屏区域，框选后可直接标注" className="screenshot-editor__canvas"
        onPointerCancel={() => { drag.current = null; setDragging(false); setPreview(null); }}
        onPointerDown={pointerDown} onPointerMove={pointerMove} onPointerUp={pointerUp} ref={canvasRef} />
      {selection && !dragging && <span className="screenshot-editor__dimensions"
        style={{ left: Math.max(8, selection.x * scaleX), top: Math.max(8, selection.y * scaleY - 29) }}>
        {selection.width} × {selection.height}
      </span>}
      {!dragging && <div aria-label="截图标注工具" className="screenshot-toolbar" role="toolbar" style={{ top: toolbarTop }}>
        {!selection ? <span className="screenshot-toolbar__hint">{image ? "拖动框选截图区域" : "正在准备截图…"}</span> : <>
          <div className="screenshot-toolbar__group">
            {TOOLS.map((item) => <button aria-label={item.label} aria-pressed={tool === item.id} disabled={busy}
              key={item.id} onClick={() => { commitText(); setTool(item.id); }} title={item.label} type="button">
              <span aria-hidden="true">{item.symbol}</span><small>{item.label}</small>
            </button>)}
          </div>
          <div aria-label="标注颜色" className="screenshot-toolbar__colors">
            {COLORS.map((value) => <button aria-label={`颜色 ${value}`} aria-pressed={color === value}
              disabled={busy} key={value} onClick={() => setColor(value)} style={{ "--swatch": value } as CSSProperties} type="button" />)}
          </div>
          <label className="screenshot-toolbar__width">粗细<select aria-label="标注粗细" disabled={busy} onChange={(event) => setWidth(Number(event.target.value))} value={width}>
            <option value={2}>细</option><option value={3}>中</option><option value={6}>粗</option>
          </select></label>
          <button disabled={busy || annotations.length === 0} onClick={() => setAnnotations((current) => current.slice(0, -1))} title="撤销 Ctrl+Z" type="button">撤销</button>
          <button disabled={busy} onClick={() => { setSelection(null); setAnnotations([]); setPreview(null); setTextDraft(null); }} type="button">重新框选</button>
          <div className="screenshot-toolbar__group">
            <button disabled={busy} onClick={() => void finish("file")} title="保存 Ctrl+S" type="button">保存</button>
            <button className="screenshot-toolbar__copy" disabled={busy} onClick={() => void finish("clipboard")} title="复制 Enter / Ctrl+C" type="button">{busy ? "处理中…" : "复制"}</button>
          </div>
        </>}
        <button aria-label="取消截图" disabled={busy} onClick={() => void close()} title="取消 Esc" type="button">×</button>
      </div>}
      {textDraft && <input aria-label="标注文字" autoFocus className="screenshot-editor__text" maxLength={500}
        onBlur={commitText} onChange={(event) => setTextDraft({ ...textDraft, value: event.target.value })}
        onKeyDown={(event) => { if (event.key === "Enter") { event.preventDefault(); event.stopPropagation(); commitText(); } }}
        placeholder="输入标注文字" style={{ left: textDraft.point.x * scaleX, top: textDraft.point.y * scaleY,
          color: textDraft.color, fontSize: textDraft.width * 6 * scaleY,
          maxWidth: Math.max(50, viewport.width - textDraft.point.x * scaleX - 12) }} value={textDraft.value} />}
      {error && <div className="screenshot-editor__error" role="alert">{error}</div>}
    </main>
  );
}
