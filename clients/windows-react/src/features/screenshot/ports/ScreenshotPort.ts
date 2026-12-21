import type { Screenshot } from "../domain/screenshot";

export interface ScreenshotPort {
  load(captureId: string): Promise<Screenshot>;
  export(captureId: string, imageUrl: string, destination: "clipboard" | "file"): Promise<boolean>;
  close(captureId: string): Promise<void>;
}
