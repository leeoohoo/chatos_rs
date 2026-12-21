import type {
  CreateLocalProjectInput,
  CreatedLocalProject,
  ProjectDirectorySelection,
} from "../domain/projectCreation";

export interface ProjectCreationPort {
  pickProjectDirectory(
    ownerUserId: string,
    presentationId: string,
  ): Promise<ProjectDirectorySelection | null>;
  discardProjectDirectorySelection(
    ownerUserId: string,
    presentationId: string,
  ): Promise<void>;
  createLocalProject(input: CreateLocalProjectInput): Promise<CreatedLocalProject>;
}
