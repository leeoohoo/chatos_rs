import { z } from "zod";

export const projectDirectorySelectionSchema = z.object({
  selectionId: z.string().min(1),
  directoryName: z.string().min(1),
});

export const createdLocalProjectSchema = z.object({
  id: z.string().min(1),
  name: z.string().min(1),
  revision: z.number().int().positive(),
});

export type ProjectDirectorySelection = z.infer<typeof projectDirectorySelectionSchema>;
export type CreatedLocalProject = z.infer<typeof createdLocalProjectSchema>;

export interface CreateLocalProjectInput {
  ownerUserId: string;
  presentationId: string;
  selectionId: string;
  name: string;
  description: string;
}

export function normalizedProjectName(value: string): string {
  return value.trim();
}

export function canSubmitProject(input: {
  selection: ProjectDirectorySelection | null;
  projectName: string;
  isPicking: boolean;
  isSaving: boolean;
}): boolean {
  return normalizedProjectName(input.projectName).length > 0
    && input.selection != null
    && !input.isPicking
    && !input.isSaving;
}
