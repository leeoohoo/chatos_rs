import type { RuntimeContextView } from './types.js';

function clean(value: string | undefined): string | undefined {
  const normalized = value?.trim();
  return normalized || undefined;
}

export function readRuntimeContext(environment: NodeJS.ProcessEnv = process.env): RuntimeContextView {
  const rawKind = clean(environment.CHATOS_CONTEXT_SCOPE);
  const projectId = clean(environment.CHATOS_PROJECT_ID);
  const workspaceId = clean(environment.CHATOS_WORKSPACE_ID);
  const kind: RuntimeContextView['kind'] = rawKind === 'project' && projectId
    ? 'project'
    : rawKind === 'workspace' && workspaceId
      ? 'workspace'
      : 'device';
  return {
    kind,
    ...(projectId ? { projectId } : {}),
    ...(clean(environment.CHATOS_PROJECT_NAME) ? { projectName: clean(environment.CHATOS_PROJECT_NAME) } : {}),
    ...(workspaceId ? { workspaceId } : {}),
    workspaceBound: Boolean(workspaceId),
    ...(workspaceId ? { projectToolsRoot: '.' as const } : {})
  };
}
