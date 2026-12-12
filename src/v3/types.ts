import type { LogLevel } from '../logger';

/** Comparison operators the v3 filter contract defines. */
export type FilterOp =
  | 'eq'
  | 'ne'
  | 'lt'
  | 'lte'
  | 'gt'
  | 'gte'
  | 'in'
  | 'notin'
  | 'between'
  | 'like';

/** One dynamic condition on a v3 read request. */
export interface Filter {
  column: string;
  op: FilterOp;
  value: unknown;
}

/** The paging envelope read responses carry when page was requested. */
export interface Page {
  page: number;
  size: number;
  total: number;
}

/** A paged read result. */
export interface Paged<T> {
  data: T[];
  page: Page;
}

/** The write result. */
export interface MutateResult {
  affected: number;
  insertId?: number | string;
  /**
   * True when this result came from a stored idempotency replay: the write
   * did not run again. Present only when the call carried an
   * `idempotencyKey` (contract B.2.4).
   */
  replayed?: boolean;
}

/** The upload result. */
export interface UploadResult {
  file: string;
  folder: string;
  size: number;
  url?: string;
}

/** Request headers: an object, or a per-request (possibly async) factory. */
export type JsonAdapterHeaders =
  | Record<string, string>
  | (() => Record<string, string> | Promise<Record<string, string>>);

/** Settings accepted by configure. */
export interface JsonAdapterOptions {
  /** query endpoint, e.g. '/common/adapter/json_adapter.php' */
  endpoint?: string;
  /** upload endpoint; defaults to the script-directory upload path */
  uploadEndpoint?: string;
  /** extra headers sent with every v3 request */
  headers?: JsonAdapterHeaders;
  /** fetch credentials mode, default 'same-origin' */
  credentials?: RequestInit['credentials'];
  /** default request timeout in ms; no timeout when unset */
  timeout?: number;
  /** client log level */
  logLevel?: LogLevel;
  /** custom fetch implementation */
  fetch?: typeof fetch;
}

/** Resolved settings after merging configured values into the defaults. */
export type JsonAdapterSettings = JsonAdapterOptions;

/** Per-call options shared by query and mutate. */
export interface RequestOptions {
  /** cancels the request */
  signal?: AbortSignal;
  /** overrides the configured timeout for this call */
  timeout?: number;
}

/** Options for a read. */
export interface QueryOptions extends RequestOptions {
  /** dynamic conditions, sent as the filter query-string field */
  filter?: Filter[];
  /** 1-based page number; paging happens only when page is present */
  page?: number;
  /** page size; meaningful only with page */
  size?: number;
}

/** Options for a write. */
export interface MutateOptions extends RequestOptions {
  /**
   * Idempotency key sent as the `Idempotency-Key` header (contract B.2.4):
   * 1 to 128 visible ASCII characters. Retrying with the same key and the
   * same parameters answers the stored response instead of running the
   * write twice. No automatic retries happen.
   */
  idempotencyKey?: string;
}

/** Options for an upload. */
export interface UploadOptions {
  /** configured destination folder name */
  folder: string;
  /** configured rule group hint */
  type?: string;
  signal?: AbortSignal;
  /** receives loaded/total byte counts when given */
  onProgress?: (progress: {
    loaded: number;
    total: number;
    percent: number;
  }) => void;
}
