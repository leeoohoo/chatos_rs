import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { publicError, ScoutError } from './errors.js';
import { readRuntimeEnvironment } from './runtime-context.js';
import { ResultRepository } from './result-repository.js';
import { SourceRepository } from './source-repository.js';
import { MODEL_TOOL_NAMES, TOOL_DEFINITIONS } from './tool-definitions.js';

const repository = new SourceRepository();
const runtime = readRuntimeEnvironment();
const runtimeContext = Object.freeze(runtime.publicContext);
await repository.initialize();
const resultRepository = new ResultRepository(repository.dataRoot, runtimeContext, {
  hostScopeId: runtime.scopeId,
  workspaceRoot: runtime.workspaceRoot
});
await resultRepository.initialize();

const resultAccess = Object.freeze({
  userSurface: {
    componentKey: 'design-scout-settings',
    tab: 'results',
    label: '设计结果'
  },
  modelTools: {
    list: 'design_scout_list_results',
    readPage: 'design_scout_read_result_page'
  },
  userProvidedUrlRequired: false,
  guidance: 'Do not ask the user for a result-library or preview URL. Verify project files with Host Browser/service tools; use list and readPage for published-result checks.'
});

function result(value: Record<string, unknown>, isError = false, text = JSON.stringify(value)) {
  return {
    content: [{ type: 'text' as const, text }],
    structuredContent: value,
    isError
  };
}

function argumentsObject(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return {};
  return value as Record<string, unknown>;
}

async function callTool(name: string, raw: unknown): Promise<Record<string, unknown>> {
  const input = argumentsObject(raw);
  if (name === 'design_scout_search_sources') {
    return { ...(await repository.search(input)), resultAccess, runtimeContext };
  }
  if (name === 'design_scout_save_source') {
    if (input.mode === 'create') return repository.createSource(input.source, 'ai');
    if (input.mode === 'update') return repository.updateSource(String(input.sourceId ?? ''), String(input.expectedUpdatedAt ?? ''), input.patch);
    throw new ScoutError('INVALID_ARGUMENT', 'mode must be create or update.', { field: 'mode' });
  }
  if (name === 'design_scout_set_source_enabled') return repository.setEnabled(String(input.sourceId ?? ''), input.enabled as boolean);
  if (name === 'design_scout_delete_source') return repository.deleteSource(String(input.sourceId ?? ''), String(input.expectedUpdatedAt ?? ''));
  if (name === 'design_scout_update_settings') return repository.updateSettings(Number(input.expectedStoreRevision), input.patch);
  if (name === 'design_scout_save_result') {
    return { ...(await resultRepository.save(input)), resultAccess, runtimeContext };
  }
  if (name === 'design_scout_publish_project_files') {
    return { ...(await resultRepository.publishProjectFiles(input)), resultAccess, runtimeContext };
  }
  if (name === 'design_scout_list_results') {
    return { ...(await resultRepository.listForModel(input)), resultAccess, runtimeContext };
  }
  if (name === 'design_scout_read_result_page') {
    return { ...(await resultRepository.readForModel(input)), resultAccess, runtimeContext };
  }
  throw new Error(`Unknown tool: ${name}`);
}

const server = new Server(
  { name: 'chatos-web-design-scout', version: __PACKAGE_VERSION__ },
  { capabilities: { tools: {} } }
);
server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: [...TOOL_DEFINITIONS] }));
server.setRequestHandler(CallToolRequestSchema, async (request) => {
  if (!MODEL_TOOL_NAMES.has(request.params.name)) return result(publicError(new Error('Unknown tool.')), true);
  try {
    const value = await callTool(request.params.name, request.params.arguments ?? {});
    return result(value, false, request.params.name === 'design_scout_read_result_page'
      ? `Loaded saved design result page ${String((value.page as { id?: string } | undefined)?.id ?? '')}.`
      : JSON.stringify(value));
  }
  catch (error) { return result(publicError(error), true); }
});
await server.connect(new StdioServerTransport());
