import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { publicError, ScoutError } from './errors.js';
import { readRuntimeEnvironment } from './runtime-context.js';
import { DesignLibrary, type Viewport } from './design-library.js';
import { callDesignTool, designToolNames } from './design-tools.js';
import { SourceRepository } from './source-repository.js';
import { MODEL_TOOL_NAMES, TOOL_DEFINITIONS } from './tool-definitions.js';

const repository = new SourceRepository();
const runtime = readRuntimeEnvironment();
const runtimeContext = Object.freeze(runtime.publicContext);
await repository.initialize();
const library = new DesignLibrary(repository.dataRoot, runtimeContext.kind === 'project' ? runtimeContext.projectId : undefined);

const resultAccess = Object.freeze({
  userSurface: {
    componentKey: 'design-scout-settings',
    tab: 'results',
    label: '设计结果'
  },
  modelTools: {
    list: 'design_scout_list_designs',
    readSvg: 'design_scout_read_svg',
    readFile: 'design_scout_read_site_file'
  },
  userProvidedUrlRequired: false,
  guidance: 'Use the design library tools directly. ChatOS supplies the selected project, design and preview context.'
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
    const { projectId: _projectId, workspaceId: _workspaceId, ...context } = runtimeContext;
    return { ...(await repository.search(input)), resultAccess, runtimeContext: context };
  }
  if (name === 'design_scout_save_source') {
    if (input.mode === 'create') return repository.createSource(input.source, 'ai');
    if (input.mode === 'update') return repository.updateSource(String(input.sourceId ?? ''), String(input.expectedUpdatedAt ?? ''), input.patch);
    throw new ScoutError('INVALID_ARGUMENT', 'mode must be create or update.', { field: 'mode' });
  }
  if (name === 'design_scout_set_source_enabled') return repository.setEnabled(String(input.sourceId ?? ''), input.enabled as boolean);
  if (name === 'design_scout_delete_source') return repository.deleteSource(String(input.sourceId ?? ''), String(input.expectedUpdatedAt ?? ''));
  if (name === 'design_scout_update_settings') return repository.updateSettings(Number(input.expectedStoreRevision), input.patch);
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
    if (designToolNames.has(request.params.name)) {
      const viewports: Viewport[] = [];
      if (['design_scout_review_design', 'design_scout_check_design', 'design_scout_deliver_design'].includes(request.params.name)) {
        const { settings } = await repository.snapshot();
        if (settings.verifyDesktop) viewports.push('desktop');
        if (settings.verifyMobile) viewports.push('mobile');
        if (!viewports.length) viewports.push('desktop');
      }
      const value = await callDesignTool(library, request.params.name, request.params.arguments ?? {}, request.params._meta, viewports);
      const response = result(value.output);
      return {
        ...response,
        content: value.image ? [...response.content, value.image] : response.content,
        ...(value.host ? { _meta: { 'chatos/designContext': value.host } } : {})
      };
    }
    return result(await callTool(request.params.name, request.params.arguments ?? {}));
  }
  catch (error) { return result(publicError(error), true); }
});
await server.connect(new StdioServerTransport());
