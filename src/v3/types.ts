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

/**
 * The paging envelope read responses carry when page was requested.
 * Exactly one of `total` and `hasMore` is present: `total` (the default)
 * when the read computes the total row count, `hasMore` when the caller
 * passed `total: false` to skip the COUNT (contract B.6).
 */
export interface Page {
  page: number;
  size: number;
  /** total rows matching the query; absent when the read ran with `total: false` */
  total?: number;
  /** whether another page exists; present only when the read ran with `total: false` */
  hasMore?: boolean;
  /**
   * The opaque keyset cursor of the last returned row: send it back as
   * `after` for the next keyset page; `null` when no further page exists
   * (contract B.6). Present only on keyset reads (`after` sent).
   */
  next?: string | null;
}

/** A paged read result. */
export interface Paged<T> {
  data: T[];
  page: Page;
  /** The X-Request-Id the server answered with (contract B.8); see MutateResult.requestId. */
  requestId?: string;
}

/** The write result. */
export interface MutateResult {
  affected: number;
  insertId?: number | string;
  /**
   * The X-Request-Id the server answered with (contract B.8), read from the
   * response header. Undefined when the header is not readable — a
   * cross-origin response must expose it
   * (`Access-Control-Expose-Headers: X-Request-Id`) for browser code to
   * read it.
   */
  requestId?: string;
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
  /** The X-Request-Id the server answered with (contract B.8); see MutateResult.requestId. */
  requestId?: string;
  folder: string;
  size: number;
  url?: string;
  /**
   * The stored path (`<folder>/<file>`) to claim this upload with: pass it
   * in `mutate`/`batch` `uploads` so the write that uses the file marks it
   * claimed in the same transaction (contract B.9). Present only while the
   * site configures upload tracking; absent otherwise.
   */
  path?: string;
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
  /**
   * Request id sent as the `X-Request-Id` header (contract B.8): 1 to 64
   * characters from `A-Z a-z 0-9 . _ -`. The server echoes a valid value in
   * the response header (and logs it); any other value is ignored there and
   * a generated id is used instead. The resolved value is exposed on the
   * result and on JsonAdapterError as `requestId`.
   */
  requestId?: string;
}

/** Options for a read. */
export interface QueryOptions extends RequestOptions {
  /**
   * Send the read in the POST request body instead of the GET query string
   * (contract B.2.5): `{ "read": { name, params, filter, page, size, total
   * } }` with real JSON types. Explicit opt-in only — never automatic — so a
   * client built for body reads keeps working against an older server only
   * when the caller asks for it. Use it for long filter lists that would not
   * fit in a URL, and to keep parameter values out of access logs. The
   * response is exactly what the same read answers over GET.
   */
  body?: boolean;
  /** dynamic conditions, sent as the filter query-string field (or inside the read object when `body` is set) */
  filter?: Filter[];
  /** 1-based page number; paging happens only when page is present */
  page?: number;
  /** page size; meaningful only with page */
  size?: number;
  /**
   * Whether the adapter computes the total row count. The default (`true`)
   * keeps today's request and response; `false` skips the COUNT, fetches
   * size + 1 rows and answers `page.hasMore` with no `total` (contract B.6).
   * Meaningful only with page.
   */
  total?: boolean;
  /**
   * Keyset (cursor) paging cursor (contract B.6): `null` (or an empty
   * string) asks for the first page, a cursor from an earlier response's
   * `page.next` for the page after it. The query must declare a keyset;
   * `after` beside `page` or `total` is refused with 400. `size` applies
   * exactly as in page paging. Works with `body: true` and with `queryAll`
   * entries.
   */
  after?: string | null;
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
  /**
   * Claimed upload paths (contract B.9): 1 to 50 `path` values from earlier
   * upload responses. The adapter marks them claimed inside this write's
   * transaction — an unknown or already-claimed path rolls the write back
   * (409 `upload_unclaimed`). Omitted, the request is exactly as before.
   */
  uploads?: string[];
}

/** Options for an upload. */
export interface UploadOptions {
  /** configured destination folder name */
  folder: string;
  /** configured rule group hint */
  type?: string;
  signal?: AbortSignal;
  /** request id sent as the `X-Request-Id` header (see RequestOptions.requestId) */
  requestId?: string;
  /** receives loaded/total byte counts when given */
  onProgress?: (progress: {
    loaded: number;
    total: number;
    percent: number;
  }) => void;
}
