import { invoke } from "@tauri-apps/api/core";
import { screenshotSchema } from "../domain/screenshot";
import type { ScreenshotPort } from "../ports/ScreenshotPort";

export class TauriScreenshotAdapter implements ScreenshotPort {
  async load(captureId: string) {
    return screenshotSchema.parse(await invoke("load_screenshot_capture", { captureId }));
  }

  async export(captureId: string, imageUrl: string, destination: "clipboard" | "file") {
    return invoke<boolean>("export_screenshot_capture", { input: { captureId, imageUrl, destination } });
  }

  async close(captureId: string) {
    await invoke("close_screenshot_capture", { captureId });
  }
}
