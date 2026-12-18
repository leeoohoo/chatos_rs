import { ScoutError } from './errors.js';
import { objectValue, rejectUnknown, stringValue } from './source-schema.js';

export type VisualSample = { pixels: string; issues: string[]; animations: number; reducedMotion: boolean };
// A delayed frame is evidence of observation. The delta can come from a
// transition or a content change; it does not rate animation quality.
export function changedCells(a: Buffer, b: Buffer, stopAfter = 768) {
  let changed = 0;
  for (let i = 0; i < a.length; i += 3) {
    if (Math.abs(a[i]! - b[i]!) > 6 || Math.abs(a[i + 1]! - b[i + 1]!) > 6
      || Math.abs(a[i + 2]! - b[i + 2]!) > 6) {
      if (++changed > stopAfter) break;
    }
  }
  return changed;
}

// A palette swap can change every RGB cell while leaving all the edges in
// place. Compare horizontal and vertical contrast at the same positions.
// Require a very close match and enough structure before rejecting a study.
export function sameComposition(a: Buffer, b: Buffer) {
  if (changedCells(a, b, 15) <= 15) return true;
  const contrast = (image: Buffer, i: number, j: number) => Math.max(
    Math.abs(image[i]! - image[j]!), Math.abs(image[i + 1]! - image[j + 1]!),
    Math.abs(image[i + 2]! - image[j + 2]!));
  let aa = 0, bb = 0, ab = 0, edges = 0;
  function compare(i: number, j: number) {
    const x = contrast(a, i, j), y = contrast(b, i, j);
    if (x >= 12 && y >= 12) edges++;
    aa += x * x;
    bb += y * y;
    ab += x * y;
  }
  for (let i = 0; i < a.length; i += 3) {
    if (i % 96) compare(i, i - 3);
    if (i >= 96) compare(i, i - 96);
  }
  return edges >= 24 && ab / Math.sqrt(aa * bb) > 0.995;
}

export type Finding = { path: string; reason: string };
export type Review = {
  intent: string; observation: string; decision: string; pass: boolean;
  motion?: string; similarityReason?: string;
};

// Only the authenticated Host submits this downsampled 32 × 24 RGB image.
// Keep this out of model-facing receipts. The actual screenshot is in the preview.
export function visualSample(value: unknown): VisualSample | undefined {
  if (value === undefined) return undefined; // Hosts before visual diagnostics
  const sample = objectValue(value, 'visual');
  const { pixels, issues, animations, reducedMotion } = sample;
  if (typeof pixels !== 'string' || !/^[a-zA-Z0-9+/]{3072}$/.test(pixels)
      || !Array.isArray(issues) || issues.length > 12 || typeof reducedMotion !== 'boolean'
      || typeof animations !== 'number' || !Number.isInteger(animations) || animations < 0) {
    throw new ScoutError('INVALID_ARGUMENT', 'Invalid Host visual evidence.');
  }
  return { pixels, issues: issues.map(issue => stringValue(issue, 'issue', 1, 200)), animations, reducedMotion };
}

export function reviewValue(value: unknown): Review {
  const input = objectValue(value, 'review');
  rejectUnknown(input, ['pass', 'intent', 'observation', 'decision', 'motion', 'similarityReason']);
  if (typeof input.pass !== 'boolean') throw new ScoutError('INVALID_ARGUMENT', 'Set pass to true or false.');
  const result: Review = {
    pass: input.pass,
    intent: stringValue(input.intent, 'intent', 4, 600),
    observation: stringValue(input.observation, 'observation', 8, 1200),
    decision: stringValue(input.decision, 'decision', 8, 1200)
  };
  if (input.motion !== undefined) result.motion = stringValue(input.motion, 'motion', 4, 600);
  if (input.similarityReason !== undefined) result.similarityReason = stringValue(input.similarityReason, 'similarityReason', 8, 600);
  return result;
}

export function emptyDocument(source: string, svg: boolean) {
  const markup = source.replace(/<!--[\s\S]*?-->/g, '');
  if (svg) {
    return !/<(?:text|path|rect|image|circle|ellipse|line|polygon|polyline|use)\b/i.test(
      markup.replace(/<defs\b[^>]*>[\s\S]*?<\/defs>/gi, ''));
  }
  // Script-rendered pages, CSS artwork and media must be judged from the Host render.
  if (/<(?:script|style|canvas|img|video|svg|input|button|picture|object)\b|<link\b[^>]*stylesheet|\bstyle\s*=/i.test(markup)) return false;
  return !markup.replace(/<head\b[^>]*>[\s\S]*?<\/head>/gi, '').replace(/<[^>]*>|&nbsp;|&#160;/gi, '').trim();
}

export function visualReport(frames: { label: string; viewport: string; visual?: VisualSample }[]) {
  const findings: Finding[] = [];
  const similar: { first: string; second: string; viewport: string; matchingPercent: number }[] = [];
  const seen = new Map<string, { label: string; pixels: Buffer }[]>();
  let unmeasured = 0;
  for (const { label, viewport, visual } of frames) {
    if (!visual) { unmeasured++; continue; }
    for (const issue of visual.issues) findings.push({ path: label, reason: viewport + ': ' + issue });
    const pixels = Buffer.from(visual.pixels, 'base64');
    if (pixels.every((v, i) => v === pixels[i % 3])) {
      findings.push({ path: label, reason: viewport + ': Single-color preview. Wait for visible content and render again.' });
    }
    const peers = seen.get(viewport) ?? [];
    // Compare like-sized views only. Similarity is a review prompt, never a ban
    // on shared navigation or intentional state variations.
    if (similar.length < 12) for (const other of peers) {
      const same = 768 - changedCells(pixels, other.pixels, 192);
      if (same >= 0.75 * 768) {
        similar.push({ first: other.label, second: label, viewport, matchingPercent: Math.round(same * 100 / 768) });
        break;
      }
    }
    peers.push({ label, pixels });
    seen.set(viewport, peers);
  }
  return { findings, similar, unmeasured };
}
