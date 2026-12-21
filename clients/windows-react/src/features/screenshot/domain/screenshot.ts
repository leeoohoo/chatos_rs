import { z } from "zod";

export const screenshotSchema = z.object({
  id: z.string().uuid(),
  width: z.number().int().positive().max(32768),
  height: z.number().int().positive().max(32768),
  imageUrl: z.string().startsWith("data:image/png;base64,"),
});

export type Screenshot = z.infer<typeof screenshotSchema>;
export type Point = { x: number; y: number };
export type Selection = Point & { width: number; height: number };
export type DrawingTool = "pen" | "rectangle" | "arrow" | "text";
export type Annotation = {
  tool: DrawingTool;
  color: string;
  width: number;
  points: Point[];
  text?: string;
};

export function selectionBetween(start: Point, end: Point): Selection {
  return {
    x: Math.round(Math.min(start.x, end.x)),
    y: Math.round(Math.min(start.y, end.y)),
    width: Math.round(Math.abs(end.x - start.x)),
    height: Math.round(Math.abs(end.y - start.y)),
  };
}

export function clampPoint(point: Point, bounds: Selection): Point {
  return {
    x: Math.max(bounds.x, Math.min(bounds.x + bounds.width, point.x)),
    y: Math.max(bounds.y, Math.min(bounds.y + bounds.height, point.y)),
  };
}

export function drawAnnotations(context: CanvasRenderingContext2D, annotations: Annotation[]) {
  for (const annotation of annotations) {
    const start = annotation.points[0];
    const end = annotation.points.at(-1);
    if (!start || !end) continue;
    context.save();
    context.strokeStyle = annotation.color;
    context.fillStyle = annotation.color;
    context.lineWidth = annotation.width;
    context.lineCap = "round";
    context.lineJoin = "round";
    if (annotation.tool === "text") {
      context.font = `600 ${annotation.width * 6}px "Segoe UI", sans-serif`;
      context.textBaseline = "top";
      context.fillText(annotation.text ?? "", start.x, start.y);
    } else if (annotation.tool === "rectangle") {
      context.strokeRect(start.x, start.y, end.x - start.x, end.y - start.y);
    } else {
      context.beginPath();
      context.moveTo(start.x, start.y);
      for (const point of annotation.points.slice(1)) context.lineTo(point.x, point.y);
      if (annotation.points.length === 1) context.lineTo(start.x + 0.01, start.y);
      if (annotation.tool === "arrow") {
        const angle = Math.atan2(end.y - start.y, end.x - start.x);
        const length = annotation.width * 5;
        for (const offset of [-Math.PI / 6, Math.PI / 6]) {
          context.moveTo(end.x, end.y);
          context.lineTo(end.x - length * Math.cos(angle + offset), end.y - length * Math.sin(angle + offset));
        }
      }
      context.stroke();
    }
    context.restore();
  }
}

export function renderScreenshot(image: HTMLImageElement, selection: Selection, annotations: Annotation[]): string {
  const canvas = document.createElement("canvas");
  canvas.width = selection.width;
  canvas.height = selection.height;
  const context = canvas.getContext("2d");
  if (!context) throw new Error("无法绘制截图，请重新截屏。");
  context.drawImage(image, selection.x, selection.y, selection.width, selection.height, 0, 0, selection.width, selection.height);
  context.translate(-selection.x, -selection.y);
  drawAnnotations(context, annotations);
  return canvas.toDataURL("image/png");
}
