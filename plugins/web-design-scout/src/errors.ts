import type { ScoutSettings, SourceView } from './types.js';

export type ScoutErrorCode =
  | 'INVALID_ARGUMENT'
  | 'SOURCE_NOT_FOUND'
  | 'DUPLICATE_URL'
  | 'BUILTIN_FIELD_READ_ONLY'
  | 'BUILTIN_SOURCE_DELETE_FORBIDDEN'
  | 'WRITE_CONFLICT'
  | 'RESULT_LIMIT_EXCEEDED'
  | 'RESULT_NOT_FOUND'
  | 'PROJECT_REQUIRED'
  | 'HOST_UPGRADE_REQUIRED'
  | 'TARGET_REQUIRED'
  | 'AMBIGUOUS_DESIGN'
  | 'AMBIGUOUS_BOARD'
  | 'DUPLICATE_DESIGN'
  | 'DUPLICATE_BOARD'
  | 'DUPLICATE_FILE'
  | 'BOARD_NOT_FOUND'
  | 'FILE_NOT_FOUND'
  | 'INVALID_SVG'
  | 'INVALID_PATH'
  | 'INVALID_CONTENT'
  | 'INVALID_TARGET'
  | 'DRAFT_REQUIRED'
  | 'WRONG_KIND'
  | 'RESULT_TOO_LARGE'
  | 'STORE_BUSY'
  | 'STORE_CORRUPT'
  | 'UNSUPPORTED_STORE_VERSION'
  | 'INTERNAL_ERROR';

export class ScoutError extends Error {
  constructor(
    public readonly code: ScoutErrorCode,
    message: string,
    public readonly details: {
      field?: string;
      retryable?: boolean;
      currentStoreRevision?: number;
      currentSource?: SourceView;
      currentSettings?: ScoutSettings;
    } = {}
  ) {
    super(message);
    this.name = 'ScoutError';
  }
}

export function publicError(error: unknown): Record<string, unknown> {
  const value = error instanceof ScoutError
    ? error
    : new ScoutError('INTERNAL_ERROR', 'Web Design Scout could not complete the operation.');
  return {
    error: {
      code: value.code,
      message: value.message,
      ...(value.details.field ? { field: value.details.field } : {}),
      retryable: value.details.retryable ?? ['WRITE_CONFLICT', 'STORE_BUSY'].includes(value.code),
      ...(value.details.currentStoreRevision !== undefined
        ? { currentStoreRevision: value.details.currentStoreRevision }
        : {}),
      ...(value.details.currentSource ? { currentSource: value.details.currentSource } : {}),
      ...(value.details.currentSettings ? { currentSettings: value.details.currentSettings } : {})
    }
  };
}
