export const SOURCE_KINDS = [
  'showcase', 'product-ui', 'component', 'typography', 'color',
  'photo', 'illustration', 'icon', 'motion'
] as const;
export type SourceKind = typeof SOURCE_KINDS[number];

export const SOURCE_VISIBILITIES = ['full', 'preview', 'partial', 'unknown'] as const;
export type SourceVisibility = typeof SOURCE_VISIBILITIES[number];
export const SOURCE_USAGES = ['inspiration-only', 'assets-with-license'] as const;
export type SourceUsage = typeof SOURCE_USAGES[number];
export const SOURCE_ORIGINS = ['builtin', 'user', 'ai'] as const;
export type SourceOrigin = typeof SOURCE_ORIGINS[number];
export const SOURCE_AVAILABILITIES = ['available', 'limited', 'unavailable'] as const;
export type SourceAvailability = typeof SOURCE_AVAILABILITIES[number];

export interface DesignSource {
  id: string;
  url: string;
  normalizedUrl: string;
  title: string;
  description?: string;
  kind: SourceKind;
  tags: string[];
  industries: string[];
  languages: string[];
  visibility: SourceVisibility;
  availability: SourceAvailability;
  accessNote?: string;
  usage: SourceUsage;
  licenseNote?: string;
  origin: SourceOrigin;
  enabled: boolean;
  createdAt: string;
  updatedAt: string;
  verifiedAt?: string;
}

export type SourceView = Omit<DesignSource, 'normalizedUrl'>;

export interface SourceOverride {
  enabled?: boolean;
  description?: string;
  tags?: string[];
  industries?: string[];
  languages?: string[];
  visibility?: SourceVisibility;
  availability?: SourceAvailability;
  accessNote?: string;
  usage?: SourceUsage;
  licenseNote?: string;
  verifiedAt?: string;
  updatedAt: string;
}

export interface ScoutSettings {
  maxReferencesPerTask: number;
  allowAiDiscovery: boolean;
  verifyDesktop: boolean;
  verifyMobile: boolean;
  defaultOutput: 'auto' | 'svg' | 'static-site';
  allowRemoteAssets: boolean;
}

export interface DesignScoutStoreV1 {
  schemaVersion: 1;
  revision: number;
  updatedAt: string;
  customSources: DesignSource[];
  sourceOverrides: Record<string, SourceOverride>;
  settings: ScoutSettings;
}

export interface RuntimeContextView {
  kind: 'device' | 'workspace' | 'project';
  projectId?: string;
  projectName?: string;
  workspaceId?: string;
  workspaceBound: boolean;
  projectToolsRoot?: '.';
}

export interface RuntimeEnvironment {
  publicContext: RuntimeContextView;
  scopeId?: string;
  workspaceRoot?: string;
}

export const DEFAULT_SETTINGS: ScoutSettings = {
  maxReferencesPerTask: 5,
  allowAiDiscovery: true,
  verifyDesktop: true,
  verifyMobile: true,
  defaultOutput: 'auto',
  allowRemoteAssets: false
};
