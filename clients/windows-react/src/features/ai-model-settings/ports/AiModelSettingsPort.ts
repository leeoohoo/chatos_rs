import type {
  AiModelConfigurationDraft,
  AiModelProviderDraft,
  AiModelSettingsSnapshot,
} from "../domain/aiModelSettings";

export type MemorySyncAction =
  | { kind: "inspect" | "generate" | "exchange" | "disconnect" }
  | { kind: "enroll"; code: string }
  | { kind: "revoke"; target: string };
export interface MemorySyncState {
  enabled: boolean;
  code?: string;
  status?: { device: string; devices: string[]; uploaded: number; downloaded: number; more: boolean };
}

export interface DeviceHistory {
  total: number;
  entries: { id: string; conversation: string; role: string; text: string; created_at: string }[];
  more: boolean;
}
export interface AiModelSettingsPort {
  deviceHistory?(owner: string, migrate: boolean, query: string, offset: number): Promise<DeviceHistory>;
  syncMemory?(owner: string, action: MemorySyncAction): Promise<MemorySyncState>;
  setDeviceMemoryNextLaunch?(active: boolean): Promise<void>;
  reloadDeviceHost?(ownerUserId: string): Promise<void>;
  load(ownerUserId: string): Promise<AiModelSettingsSnapshot>;
  save(ownerUserId: string, draft: AiModelConfigurationDraft): Promise<AiModelSettingsSnapshot>;
  createProvider(ownerUserId: string, draft: AiModelProviderDraft): Promise<AiModelSettingsSnapshot>;
  updateProvider(ownerUserId: string, draft: AiModelProviderDraft): Promise<AiModelSettingsSnapshot>;
  refreshProvider(ownerUserId: string, providerId: string): Promise<AiModelSettingsSnapshot>;
  deleteProvider(ownerUserId: string, providerId: string): Promise<AiModelSettingsSnapshot>;
}
