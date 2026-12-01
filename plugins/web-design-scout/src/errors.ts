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
  | 'WORKSPACE_ROOT_UNAVAILABLE'
  | 'PAGE_COUNT_MISMATCH'
  | 'PAGE_PATH_OUTSIDE_WORKSPACE'
  | 'PAGE_FILE_NOT_FOUND'
  | 'PAGE_FORMAT_MISMATCH'
  | 'PAGE_TOO_LARGE'
  | 'RESULT_TOO_LARGE'
  | 'DUPLICATE_PAGE_KEY'
  | 'DUPLICATE_PAGE_PATH'
  | 'VERIFICATION_FILE_FORBIDDEN'
  | 'CONTENT_TOO_LARGE'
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
