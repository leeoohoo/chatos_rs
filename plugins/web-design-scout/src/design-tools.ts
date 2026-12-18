import { DesignLibrary, assetPath, designKind, versionValue, type Selection, type Viewport } from './design-library.js';
import { ScoutError } from './errors.js';
import { objectValue, optionalString, rejectUnknown, stringValue } from './source-schema.js';

const metadataKey = 'chatos/designContext';
const name = (value: unknown, label: string) => optionalString(value, label, 160);
const text = { type: 'string', minLength: 1, maxLength: 160 };
const content = { type: 'string', minLength: 1, maxLength: 1_000_000 };
const kind = { type: 'string', enum: ['svg', 'static-site'] };
const version = { type: 'string', enum: ['draft', 'delivered'] };
const board = { title: text, variant: { ...text, maxLength: 80 } };
const policy = {
  'chatos/policyVersion': 1,
  'chatos/riskLevel': 'low',
  'chatos/approvalMode': 'none',
  'chatos/timeoutMs': 30_000,
  'chatos/toolResultMaxChars': 2_200_000,
  'chatos/skillGate': { allOf: ['web-design-scout'] }
};

function tool(name: string, description: string, properties: Record<string, unknown>,
  required: string[] = [], readOnly = false, destructive = false, billable = false) {
  return {
    name: 'design_scout_' + name,
    description,
    inputSchema: { type: 'object' as const, properties, required, additionalProperties: false },
    annotations: { readOnlyHint: readOnly, destructiveHint: destructive, openWorldHint: billable },
    _meta: billable ? mediaPolicy : destructive ? { ...policy, 'chatos/riskLevel': 'high', 'chatos/approvalMode': 'per_call' } : policy
  };
}

const note = (minLength: number, maxLength: number) => ({ type: 'string', minLength, maxLength });
const mediaPolicy = { ...policy, 'chatos/approvalMode': 'per_call', 'chatos/riskLevel': 'high',
  'chatos/effect': 'billable', 'chatos/timeoutMs': 300_000 };

export const designTools = [
  tool('list_designs', 'Search this project’s design library. Listing does not select an edit target.', {
    query: text, kind, limit: { type: 'integer', minimum: 1, maximum: 20 }
  }, [], true),
  tool('select_design', 'Select an exact named design or use the selection already attached by ChatOS. Select draft for editing or delivered for implementation.', {
    title: text, kind, version
  }),
  tool('create_design', 'Start a draft. Default explore: render alternatives of ONE screen, save_direction, then choose_direction. Use specified only for an already settled composition or an explicit single concept.', {
    title: text, kind, motionRequired: { type: 'boolean' }, directionMode: { type: 'string', enum: ['explore', 'specified'], default: 'explore' }, summary: { type: 'string', minLength: 1, maxLength: 500 }
  }, ['title', 'kind']),
  tool('save_direction', 'Snapshot one rendered composition and its actual files. Replace the same screen for a different visual idea. Save 2–3 before choosing.', {
    name: note(1, 80), focus: note(4, 500), replace: { type: 'boolean' }
  }, ['name', 'focus']),
  tool('choose_direction', 'Promote a named alternative to the editable draft. Retains its files and comparison notes, discards unselected temporary files. Respect pending user choice.', {
    name: note(1, 80), reason: note(4, 600)
  }, ['name', 'reason']),
  tool('generate_artwork', 'Billable. Send the approved art brief to the configured ChatOS image model. Save one new original JPEG asset inside the selected static site draft. Never retry a paid call automatically.', {
    path: note(5, 512), prompt: note(10, 3000), shape: { type: 'string', enum: ['landscape', 'portrait', 'square'] }
  }, ['path', 'prompt', 'shape'], false, false, true),
  tool('critique_preview', 'Billable. With authorization, send the currently open preview screenshot and brief to an independent vision model for critique. Returns advice, never an approval.', {
    brief: note(8, 2000)
  }, ['brief'], false, false, true),
  tool('start_edit', 'Open the draft of the currently selected design for editing. Creates a draft from the selected delivered version when needed.', {}),
  tool('read_svg', 'Read one SVG board. Omit the title and variant for the already selected board.', board, [], true),
  tool('save_svg', 'Add a self-contained SVG board or replace an existing board in the selected draft.', {
    ...board, group: text, svg: content, mode: { type: 'string', enum: ['add', 'replace'] }
  }, ['mode', 'svg']),
  tool('list_site_files', 'Read the selected site entry, routes and file manifest.', {
    prefix: { ...text, maxLength: 512 }, offset: { type: 'integer', minimum: 0, maximum: 400 },
    limit: { type: 'integer', minimum: 1, maximum: 100 }
  }, [], true),
  tool('read_site_file', 'Read one site file by its site-relative path.', { path: { ...text, maxLength: 512 } }, ['path'], true),
  tool('save_site_files', 'Write, move, or remove a batch of files in the selected site draft. Drafts may contain incomplete references.', {
    entry: { ...text, maxLength: 512 },
    changes: {
      type: 'array', minItems: 1, maxItems: 40,
      items: {
        oneOf: [
          { properties: { op: { const: 'write' }, path: { ...text, maxLength: 512 }, text: content }, required: ['op', 'path', 'text'], additionalProperties: false },
          { properties: { op: { const: 'write' }, path: { ...text, maxLength: 512 }, attachment: { ...text, maxLength: 256 } }, required: ['op', 'path', 'attachment'], additionalProperties: false },
          { properties: { op: { const: 'move' }, path: { ...text, maxLength: 512 }, to: { ...text, maxLength: 512 } }, required: ['op', 'path', 'to'], additionalProperties: false },
          { properties: { op: { const: 'remove' }, path: { ...text, maxLength: 512 } }, required: ['op', 'path'], additionalProperties: false }
        ], type: 'object'
      }
    }
  }, ['changes']),
  tool('open_design_preview', 'Render an exact SVG board or site route in the isolated Host preview. Receives the rendered image and browser diagnostics.', {
    ...board, waitMs: { type: 'integer', minimum: 0, maximum: 3000 }, route: { ...text, maxLength: 512 }, viewport: { type: 'string', enum: ['desktop', 'mobile'] }
  }),
  tool('inspect_design_preview', 'Inspect the currently open preview or click an observed element in the isolated site. Use selectors grounded in the previous preview response.', {
    click: { type: 'string', minLength: 1, maxLength: 256 },
    waitMs: { type: 'integer', minimum: 0, maximum: 3000 },
    scroll: { type: 'integer', minimum: -3000, maximum: 3000 }
  }),
  tool('review_design', 'Record a visual decision on the rendered draft. Compare intent to observations, give a concrete decision, address flagged similarities and requested motion. A rejection requires edits.', {
    intent: note(4, 600), observation: note(8, 1200), decision: note(8, 1200), pass: { type: 'boolean' },
    motion: note(4, 600), similarityReason: note(8, 600)
  }, ['intent', 'observation', 'decision', 'pass']),
  tool('check_design', 'Check local resources, rendered evidence, clipping, similar frames and current visual review. Follow next before delivery.', {}, [], true),
  tool('deliver_design', 'Mark this exact checked draft as delivered and switch the binding to that version.', {}),
  tool('delete_design', 'Remove an explicitly requested design, draft or SVG board. Use only when the user has named or selected the deletion target.', {
    ...board, scope: { type: 'string', enum: ['design', 'draft', 'board'] }
  }, ['scope'], false, true)
];
export const designToolNames = new Set(designTools.map(item => item.name));

export function viewportValue(value: unknown): Viewport {
  if (value === undefined || value === 'desktop') return 'desktop';
  if (value === 'mobile') return 'mobile';
  throw new ScoutError('INVALID_ARGUMENT', 'Select desktop or mobile.');
}

export function selectionValue(raw: unknown): Selection {
  const data = objectValue(raw, 'selection');
  return {
    id: stringValue(data.id, 'selection', 1, 80),
    revision: stringValue(data.revision, 'revision', 1, 80),
    version: versionValue(data.version),
    target: optionalString(data.target, 'target', 512)
  };
}

function integer(value: unknown, fallback: number, minimum: number, maximum: number, field: string) {
  const result = value ?? fallback;
  if (typeof result !== 'number' || !Number.isInteger(result) || result < minimum || result > maximum) {
    throw new ScoutError('INVALID_ARGUMENT', field + ' must be an integer from ' + minimum + ' to ' + maximum + '.');
  }
  return result;
}

type DesignToolResult = {
  output: Record<string, unknown>;
  host?: {
    selection?: Selection | null;
    media?: 'generate' | 'critique';
    render?: { kind: string; target: string; viewport: Viewport; waitMs: number };
    inspect?: { waitMs?: number; click?: string | undefined; scroll?: number | undefined };
  };
  image?: { type: 'image'; mimeType: string; data: string };
};

export async function callDesignTool(library: DesignLibrary, nameWithPrefix: string, raw: unknown, requestMeta: unknown,
  viewports: Viewport[]): Promise<DesignToolResult> {
  const args = objectValue(raw, 'arguments');
  const definition = designTools.find(tool => tool.name === nameWithPrefix)!;
  rejectUnknown(args, Object.keys(definition.inputSchema.properties), 'arguments');
  const nameOfTool = nameWithPrefix.slice('design_scout_'.length);
  const meta = requestMeta && typeof requestMeta === 'object'
    ? (requestMeta as Record<string, unknown>)[metadataKey] : undefined;
  const context = meta && typeof meta === 'object' ? meta as Record<string, unknown> : undefined;
  if (nameOfTool === 'list_designs') {
    const limit = integer(args.limit, 12, 1, 20, 'limit');
    const designs = await library.list(name(args.query, 'query'), args.kind === undefined ? undefined : designKind(args.kind));
    return { output: { totalMatched: designs.length, designs: designs.slice(0, limit).map(item => library.modelView(item)) } };
  }
  if (context?.protocol !== 1) throw new ScoutError('HOST_UPGRADE_REQUIRED', 'Update ChatOS to use design editing and preview.');
  const selected = context.selection ? selectionValue(context.selection) : undefined;
  const requireSelection = () => {
    if (!selected) throw new ScoutError('TARGET_REQUIRED', 'Select or create a design first.');
    return selected;
  };
  const selectionResponse = <T extends { binding?: Selection }>(result: T) => {
    const { binding, ...output } = result;
    return { output, ...(binding ? { host: { selection: binding } } : {}) };
  };
  const title = name(args.title, 'title');
  const variant = name(args.variant, 'variant');
  switch (nameOfTool) {
    case 'select_design': {
      if (!title && !selected) throw new ScoutError('TARGET_REQUIRED', 'Name a design or use a card selection.');
      const desiredVersion = args.version === undefined ? undefined : versionValue(args.version);
      const desiredKind = args.kind === undefined ? undefined : designKind(args.kind);
      if (!title && selected) {
        const current = await library.describeSelection(selected);
        if (desiredKind && desiredKind !== current.design.kind) throw new ScoutError('WRONG_KIND', 'The selected design is a different type.');
        if (!desiredVersion || desiredVersion === selected.version) return selectionResponse(current);
      }
      return selectionResponse(await library.select({
        id: title ? undefined : selected?.id, title,
        kind: desiredKind, version: desiredVersion,
        target: title ? undefined : selected?.target
      }));
    }
    case 'create_design': return selectionResponse(await library.create({ directionMode: 'explore', ...args }));
    case 'save_direction': return selectionResponse(await library.saveDirection(requireSelection(), args, context.directionImage));
    case 'choose_direction': return selectionResponse(await library.chooseDirection(requireSelection(), args));
    case 'review_design': return selectionResponse(await library.review(requireSelection(), args, viewports));
    case 'critique_preview':
    case 'generate_artwork': {
      const chosen = requireSelection();
      if (context.media !== true) throw new ScoutError('HOST_UPGRADE_REQUIRED', 'This Host does not provide design media services. Use local assets and visual review.');
      if (nameOfTool === 'critique_preview') {
        stringValue(args.brief, 'brief', 8, 2000);
        await library.validateSelection(chosen);
        return { output: {}, host: { media: 'critique' } };
      }
      const path = assetPath(args.path);
      stringValue(args.prompt, 'prompt', 10, 3000);
      if (typeof args.shape !== 'string' || !['landscape', 'portrait', 'square'].includes(args.shape) || !/\.jpe?g$/i.test(path)) {
        throw new ScoutError('INVALID_ARGUMENT', 'Use a .jpg path and landscape, portrait or square.');
      }
      if (chosen.version !== 'draft') throw new ScoutError('DRAFT_REQUIRED', 'Open a draft before generating artwork.');
      await library.checkArtworkTarget(chosen, path);
      if (typeof context.artwork !== 'string') return { output: {}, host: { media: 'generate' } };
      return selectionResponse(await library.saveSiteFiles(chosen, {
        changes: [{ op: 'write', path, base64: context.artwork }]
      }, { allowBinary: true }));
    }
    case 'start_edit': return selectionResponse(await library.startEdit(requireSelection()));
    case 'read_svg': return { output: await library.readSvg(requireSelection(), title, variant) };
    case 'save_svg': return selectionResponse(await library.saveSvg(requireSelection(), args));
    case 'list_site_files': return { output: await library.listSiteFiles(requireSelection(),
      optionalString(args.prefix, 'prefix', 512), integer(args.offset, 0, 0, 400, 'offset'), integer(args.limit, 80, 1, 100, 'limit')) };
    case 'read_site_file': {
      const { image, ...output } = await library.readSiteFile(requireSelection(), args.path);
      return { output, ...(image ? { image: { type: 'image' as const, mimeType: output.mediaType, data: image.toString('base64') } } : {}) };
    }
    case 'save_site_files': {
      const assets = new Map<string, string>();
      if (Array.isArray(context.assets)) {
        for (const raw of context.assets) {
          const asset = objectValue(raw, 'Host asset');
          if (typeof asset.name === 'string' && typeof asset.base64 === 'string') assets.set(asset.name, asset.base64);
        }
      }
      return selectionResponse(await library.saveSiteFiles(requireSelection(), args, { assets }));
    }
    case 'open_design_preview': {
      const chosen = requireSelection();
      const preview = await library.preview(chosen, title, variant, optionalString(args.route, 'route', 512));
      return { output: { type: preview.kind }, host: { selection: preview.binding, render: {
        kind: preview.kind, target: preview.target, viewport: viewportValue(args.viewport), waitMs: integer(args.waitMs, 0, 0, 3000, 'waitMs')
      } } };
    }
    case 'inspect_design_preview': {
      const scroll = args.scroll;
      if (scroll !== undefined && (typeof scroll !== 'number' || !Number.isInteger(scroll) || Math.abs(scroll) > 3000)) {
        throw new ScoutError('INVALID_ARGUMENT', 'scroll must be a signed pixel count between -3000 and 3000.');
      }
      return { output: {}, host: { inspect: { waitMs: integer(args.waitMs, 0, 0, 3000, 'waitMs'), click: optionalString(args.click, 'click', 256), scroll } } };
    }
    case 'check_design': return { output: await library.check(requireSelection(), viewports) };
    case 'deliver_design': return selectionResponse(await library.deliver(requireSelection(), viewports));
    case 'delete_design': {
      if (args.scope !== 'design' && args.scope !== 'draft' && args.scope !== 'board') {
        throw new ScoutError('INVALID_ARGUMENT', 'scope must be design, draft or board.');
      }
      const deleted = await library.delete(requireSelection(), args.scope, title, variant);
      if (deleted.removed === 'design') return { output: deleted, host: { selection: null } };
      return selectionResponse(deleted);
    }
    default: throw new ScoutError('INVALID_ARGUMENT', 'Unknown design operation.');
  }
}
