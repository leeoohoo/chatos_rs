import type { PetPresentation } from "../domain/petPresentation";

export interface PetPresentationPort {
  refresh(ownerUserId: string): Promise<PetPresentation>;
  subscribe(listener: (presentation: PetPresentation) => void): Promise<() => void>;
  openTranslation(): Promise<void>;
  openRequirement?(action: string): Promise<void>;
  openQuickChat(): Promise<void>;
  openNotepad(): Promise<void>;
}
