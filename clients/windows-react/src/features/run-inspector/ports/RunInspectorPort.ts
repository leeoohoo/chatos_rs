import type {
  RunInspectorDetail,
  RunInspectorPreview,
  TaskInspectorSnapshot,
  TaskMutationReceipt,
} from "../domain/runInspector";

export interface RunInspectorLookup {
  ownerUserId: string;
  conversationId: string;
  turnId: string;
  userMessageId: string;
}

export interface TaskMutationRequest {
  ownerUserId: string;
  taskId: string;
  expectedVersion: number;
  instruction?: string;
  reason?: string;
}

export interface RunInspectorPort {
  loadGraph(lookup: RunInspectorLookup): Promise<RunInspectorPreview | null>;
  loadTask(lookup: RunInspectorLookup, taskId: string): Promise<TaskInspectorSnapshot | null>;
  loadRun(ownerUserId: string, runId: string, eventOffset: number, visibleEvents?: number): Promise<RunInspectorDetail>;
  retryTask(request: TaskMutationRequest): Promise<TaskMutationReceipt>;
  cancelTask(request: TaskMutationRequest): Promise<TaskMutationReceipt>;
  startWithoutTerminal(request: TaskMutationRequest): Promise<TaskMutationReceipt>;
  restartTask(request: TaskMutationRequest): Promise<TaskMutationReceipt>;
}
