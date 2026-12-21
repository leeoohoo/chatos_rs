import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ScreenshotSurface } from "./ScreenshotSurface";
import type { ScreenshotPort } from "../ports/ScreenshotPort";

const captureId = "eb976e5d-90a0-4a0b-bec2-17bd786906aa";
const imageUrl = "data:image/png;base64,iVBORw0KGgo=";
const context = {
  drawImage: vi.fn(), fillRect: vi.fn(), strokeRect: vi.fn(), save: vi.fn(), restore: vi.fn(),
  beginPath: vi.fn(), rect: vi.fn(), clip: vi.fn(), translate: vi.fn(),
  moveTo: vi.fn(), lineTo: vi.fn(), stroke: vi.fn(), fillText: vi.fn(),
};

beforeEach(() => {
  vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockReturnValue(context as unknown as CanvasRenderingContext2D);
  vi.spyOn(HTMLCanvasElement.prototype, "toDataURL").mockReturnValue(imageUrl);
  vi.spyOn(HTMLCanvasElement.prototype, "getBoundingClientRect").mockReturnValue({
    x: 0, y: 0, left: 0, top: 0, right: 1000, bottom: 800, width: 1000, height: 800, toJSON: () => ({}),
  });
  HTMLCanvasElement.prototype.setPointerCapture = vi.fn();
  HTMLCanvasElement.prototype.releasePointerCapture = vi.fn();
  vi.stubGlobal("PointerEvent", class extends MouseEvent {
    pointerId = 1;
  });
  vi.stubGlobal("Image", class {
    onload: (() => void) | null = null;
    onerror: (() => void) | null = null;
    set src(_value: string) { queueMicrotask(() => this.onload?.()); }
  });
});

afterEach(() => { cleanup(); vi.restoreAllMocks(); vi.unstubAllGlobals(); });

function port(): ScreenshotPort {
  return {
    load: vi.fn().mockResolvedValue({ id: captureId, width: 1000, height: 800, imageUrl }),
    export: vi.fn().mockResolvedValue(true),
    close: vi.fn().mockResolvedValue(undefined),
  };
}

async function selectArea(adapter: ScreenshotPort) {
  render(<ScreenshotSurface captureId={captureId} port={adapter} />);
  await screen.findByText("拖动框选截图区域");
  const canvas = screen.getByLabelText("拖动框选截屏区域，框选后可直接标注");
  fireEvent.pointerDown(canvas, { clientX: 100, clientY: 100, button: 0 });
  fireEvent.pointerMove(canvas, { clientX: 600, clientY: 450 });
  fireEvent.pointerUp(canvas, { clientX: 600, clientY: 450 });
  await screen.findByRole("button", { name: "画笔" });
  return canvas;
}

describe("screenshot selection and annotation", () => {
  it("keeps the screenshot open after selection and offers annotation tools", async () => {
    const adapter = port();
    await selectArea(adapter);
    expect(screen.getByText("500 × 350")).toBeInTheDocument();
    for (const name of ["画笔", "矩形", "箭头", "文字"]) expect(screen.getByRole("button", { name })).toBeEnabled();
    expect(adapter.export).not.toHaveBeenCalled();
    expect(adapter.close).not.toHaveBeenCalled();
  });

  it("draws annotations into the cropped image and closes only after copying succeeds", async () => {
    const adapter = port();
    const canvas = await selectArea(adapter);
    fireEvent.click(screen.getByRole("button", { name: "箭头" }));
    fireEvent.pointerDown(canvas, { clientX: 200, clientY: 200, button: 0 });
    fireEvent.pointerMove(canvas, { clientX: 400, clientY: 300 });
    fireEvent.pointerUp(canvas, { clientX: 400, clientY: 300 });
    fireEvent.click(screen.getByRole("button", { name: "复制" }));
    await waitFor(() => expect(adapter.close).toHaveBeenCalledWith(captureId));
    expect(adapter.export).toHaveBeenCalledWith(captureId, imageUrl, "clipboard");
    expect(context.translate).toHaveBeenCalledWith(-100, -100);
    expect(context.stroke).toHaveBeenCalled();
  });

  it("keeps annotations available when the save dialog is cancelled", async () => {
    const adapter = port();
    vi.mocked(adapter.export).mockResolvedValue(false);
    await selectArea(adapter);
    fireEvent.click(screen.getByRole("button", { name: "保存" }));
    await waitFor(() => expect(adapter.export).toHaveBeenCalledWith(captureId, imageUrl, "file"));
    await waitFor(() => expect(screen.getByRole("button", { name: "复制" })).toBeEnabled());
    expect(adapter.close).not.toHaveBeenCalled();
    expect(screen.getByRole("button", { name: "矩形" })).toBeEnabled();
  });

  it("preserves the editor after an export failure so the user can retry", async () => {
    const adapter = port();
    vi.mocked(adapter.export).mockRejectedValueOnce(new Error("复制失败")).mockResolvedValueOnce(true);
    await selectArea(adapter);
    fireEvent.click(screen.getByRole("button", { name: "复制" }));
    expect(await screen.findByRole("alert")).toHaveTextContent("复制失败");
    expect(adapter.close).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole("button", { name: "复制" }));
    await waitFor(() => expect(adapter.close).toHaveBeenCalledWith(captureId));
  });

  it("adds text before exporting without requiring another canvas click", async () => {
    const adapter = port();
    const canvas = await selectArea(adapter);
    fireEvent.click(screen.getByRole("button", { name: "文字" }));
    fireEvent.pointerDown(canvas, { clientX: 200, clientY: 200, button: 0 });
    fireEvent.change(screen.getByRole("textbox", { name: "标注文字" }), { target: { value: "需要修改" } });
    fireEvent.click(screen.getByRole("button", { name: "复制" }));
    await waitFor(() => expect(adapter.close).toHaveBeenCalledWith(captureId));
    expect(context.fillText).toHaveBeenCalledWith("需要修改", 200, 200);
  });

  it("cancels text editing before Escape cancels the screenshot", async () => {
    const adapter = port();
    const canvas = await selectArea(adapter);
    fireEvent.click(screen.getByRole("button", { name: "文字" }));
    fireEvent.pointerDown(canvas, { clientX: 200, clientY: 200, button: 0 });
    fireEvent.keyDown(window, { key: "Escape" });
    expect(screen.queryByRole("textbox", { name: "标注文字" })).not.toBeInTheDocument();
    expect(adapter.close).not.toHaveBeenCalled();
    fireEvent.keyDown(window, { key: "Escape" });
    await waitFor(() => expect(adapter.close).toHaveBeenCalledWith(captureId));
    expect(adapter.export).not.toHaveBeenCalled();
  });
});
