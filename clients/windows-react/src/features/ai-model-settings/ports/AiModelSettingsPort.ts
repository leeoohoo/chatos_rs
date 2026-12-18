import type {
  AiModelConfigurationDraft,
  AiModelProviderDraft,
  AiModelSettingsSnapshot,
} from "../domain/aiModelSettings";

export interface AiModelSettingsPort {
  setDeviceMemoryNextLaunch?(active: boolean): Promise<void>;
  reloadDeviceHost?(ownerUserId: string): Promise<void>;
  load(ownerUserId: string): Promise<AiModelSettingsSnapshot>;
  save(ownerUserId: string, draft: AiModelConfigurationDraft): Promise<AiModelSettingsSnapshot>;
  createProvider(ownerUserId: string, draft: AiModelProviderDraft): Promise<AiModelSettingsSnapshot>;
  updateProvider(ownerUserId: string, draft: AiModelProviderDraft): Promise<AiModelSettingsSnapshot>;
  refreshProvider(ownerUserId: string, providerId: string): Promise<AiModelSettingsSnapshot>;
  deleteProvider(ownerUserId: string, providerId: string): Promise<AiModelSettingsSnapshot>;
}
