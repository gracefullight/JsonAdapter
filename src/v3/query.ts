import { queryEndpoint } from './settings';
import { requestIdHeaders, sendWithReplay } from './transport';
import type {
  Filter,
  FilterOp,
  MutateOptions,
  MutateResult,
  Paged,
  QueryOptions,
  RequestOptions,
} from './types';

/**
 * One named client parameter value: a scalar (`string`, `number`, `boolean`
 * or `null`), or — for a parameter the query declares as an array parameter
 * — an array of scalars, which the adapter expands into one bound
 * placeholder per element (e.g. `WHERE id IN (:ids)`).
 */
export type QueryParamValue =
  | string
  | number
  | boolean
  | null
  | (string | number | boolean | null)[];

/**
 * Named client parameter values bound to :name placeholders. A query may also
 * declare server parameters whose values come only from the server-side auth
 * hook; those are never sent by the client (sending one is refused).
 */
export type QueryParams = Record<string, QueryParamValue>;

/**
 * Attaches the response X-Request-Id to a plain read's rows (contract B.8):
 * the rows array itself gains a `requestId` property, so `result.requestId`
 * reads it while the array stays a plain `T[]` for every other use.
 */
function withRequestId<T>(rows: T[], requestId?: string): T[] {
  if (requestId !== undefined) {
    Object.assign(rows, { requestId });
  }
  return rows;
}

/** where builds one filter object for options.filter. */
export function where(column: string, op: FilterOp, value: unknown): Filter {
  return { column, op, value };
}

function appendParam(url: string, key: string, value: string): string {
  return (
    url +
    (url.indexOf('?') === -1 ? '?' : '&') +
    encodeURIComponent(key) +
    '=' +
    encodeURIComponent(value)
  );
}

/**
 * query runs a plain read and resolves with the rows.
 */
export function query<T = Record<string, unknown>>(
  name: string,
  params?: QueryParams,
  options?: QueryOptions & { page?: undefined },
): Promise<T[]>;
/**
 * query runs a paged read and resolves with the rows and the page
 * envelope the adapter applied.
 */
export function query<T = Record<string, unknown>>(
  name: string,
  params: QueryParams | undefined,
  options: QueryOptions & { page: number },
): Promise<Paged<T>>;
/**
 * query runs a keyset (cursor) paged read and resolves with the rows and
 * the keyset page envelope (`size`, `hasMore`, `next`) the adapter applied.
 */
export function query<T = Record<string, unknown>>(
  name: string,
  params: QueryParams | undefined,
  options: QueryOptions & { after: string | null },
): Promise<Paged<T>>;
export async function query<T = Record<string, unknown>>(
  name: string,
  params?: QueryParams,
  options?: QueryOptions,
): Promise<T[] | Paged<T>> {
  const opts = options || {};
  const paged = opts.page !== undefined || opts.after !== undefined;
  if (opts.body === true) {
    // Body read (contract B.2.5): explicitly opted in, never automatic. The
    // read object carries its real JSON types; the response is exactly what
    // the same read answers over GET.
    const read: Record<string, unknown> = { name };
    if (params) {
      read.params = params;
    }
    if (opts.filter && opts.filter.length > 0) {
      read.filter = opts.filter;
    }
    if (opts.page !== undefined) {
      read.page = opts.page;
      if (opts.size !== undefined) {
        read.size = opts.size;
      }
      if (opts.total === false) {
        read.total = false;
      }
    }
    if (opts.after !== undefined) {
      // Keyset paging (contract B.6): null is the first page, a cursor the
      // next one. size rides beside it; page/total stay untouched.
      read.after = opts.after;
      if (opts.size !== undefined) {
        read.size = opts.size;
      }
    }
    const { body, requestId } = await sendWithReplay<{
      data: T[];
      page?: Paged<T>['page'];
    }>({
      method: 'POST',
      url: queryEndpoint(),
      body: JSON.stringify({ read }),
      contentType: 'application/json; charset=utf-8',
      signal: opts.signal,
      timeout: opts.timeout,
      headers: requestIdHeaders(opts.requestId),
    });
    if (paged) {
      return {
        data: body.data,
        page: body.page as Paged<T>['page'],
        requestId,
      };
    }
    return withRequestId(body.data, requestId);
  }
  let url = queryEndpoint();
  url = appendParam(url, 'name', name);
  if (params) {
    url = appendParam(url, 'params', JSON.stringify(params));
  }
  if (opts.filter && opts.filter.length > 0) {
    url = appendParam(url, 'filter', JSON.stringify(opts.filter));
  }
  if (opts.page !== undefined) {
    url = appendParam(url, 'page', String(opts.page));
    if (opts.size !== undefined) {
      url = appendParam(url, 'size', String(opts.size));
    }
    // Only an explicit false is sent: the default (and total: true) request
    // stays byte-for-byte what it is today (contract B.6).
    if (opts.total === false) {
      url = appendParam(url, 'total', 'false');
    }
  }
  if (opts.after !== undefined) {
    // Keyset paging (contract B.6): present-but-empty is the first page.
    url = appendParam(url, 'after', opts.after === null ? '' : opts.after);
    if (opts.size !== undefined) {
      url = appendParam(url, 'size', String(opts.size));
    }
  }

  const { body, requestId } = await sendWithReplay<{
    data: T[];
    page?: Paged<T>['page'];
  }>({
    method: 'GET',
    url,
    signal: opts.signal,
    timeout: opts.timeout,
    headers: requestIdHeaders(opts.requestId),
  });
  if (paged) {
    return { data: body.data, page: body.page as Paged<T>['page'], requestId };
  }
  return withRequestId(body.data, requestId);
}

/**
 * queryKeysetPages iterates a keyset (cursor) paged read until `page.next`
 * is null and resolves with every page's rows in order (contract B.6).
 * Each page comes from {@link query} with `after` set to the previous
 * page's `next` cursor (the first page uses `after: null` unless the caller
 * supplies a starting cursor in `options.after`). Only `size` (and
 * `options.body`/`filter`/`signal`/`timeout`) are taken from `options`;
 * `page` and `total` are never sent.
 */
export async function queryKeysetPages<T = Record<string, unknown>>(
  name: string,
  params?: QueryParams,
  options?: QueryOptions,
): Promise<T[][]> {
  const opts = options || {};
  const pages: T[][] = [];
  let after: string | null = opts.after ?? null;
  for (;;) {
    const result = await query<T>(name, params, {
      ...opts,
      page: undefined,
      total: undefined,
      after,
    } as QueryOptions & { after: string | null });
    pages.push(result.data);
    const next = result.page.next ?? null;
    if (next === null) {
      return pages;
    }
    after = next;
  }
}

/**
 * createIdempotencyKey makes a fresh random idempotency key (contract
 * B.2.4): a UUID from `crypto.randomUUID()` when available, with a random
 * fallback for environments without it. Pass the same key when retrying a
 * write whose outcome you do not know; the client never retries on its own.
 */
export function createIdempotencyKey(): string {
  const cryptoObject = (
    globalThis as { crypto?: { randomUUID?: () => string } }
  ).crypto;
  if (cryptoObject && typeof cryptoObject.randomUUID === 'function') {
    return cryptoObject.randomUUID();
  }
  const hex = '0123456789abcdef';
  let key = '';
  for (let i = 0; i < 16; i++) {
    const byte = Math.floor(Math.random() * 256);
    key += hex[(byte >> 4) & 0xf] + hex[byte & 0xf];
  }
  return (
    key.slice(0, 8) +
    '-' +
    key.slice(8, 12) +
    '-4' +
    key.slice(12, 15) +
    '-' +
    hex[(8 + Math.floor(Math.random() * 4)) & 0xf] +
    key.slice(15, 18) +
    '-' +
    key.slice(18, 32)
  );
}

/**
 * The Idempotency-Key header for a keyed write, or undefined when the call
 * carries no key. A key is 1 to 128 visible ASCII characters (contract
 * B.2.4); anything else is refused by the server with 400 bad_request.
 */
function idempotencyHeaders(
  key: string | undefined,
): Record<string, string> | undefined {
  return key === undefined ? undefined : { 'Idempotency-Key': key };
}

/**
 * mutate runs a write query and resolves with the affected row count
 * (and the insert identity when the database reports one). With
 * `options.idempotencyKey` the request carries an Idempotency-Key header
 * and the result gains `replayed` — true when the server answered the
 * stored response instead of running the write again (contract B.2.4).
 * With `options.uploads` the body also carries the claimed upload paths,
 * marked claimed in the same transaction (contract B.9).
 */
export async function mutate(
  name: string,
  params?: QueryParams,
  options?: MutateOptions,
): Promise<MutateResult> {
  const opts = options || {};
  const payload: { name: string; params: QueryParams; uploads?: string[] } = {
    name,
    params: params || {},
  };
  if (opts.uploads !== undefined) {
    payload.uploads = opts.uploads;
  }
  const { body, replayed, requestId } = await sendWithReplay<MutateResult>({
    method: 'POST',
    url: queryEndpoint(),
    body: JSON.stringify(payload),
    contentType: 'application/json; charset=utf-8',
    signal: opts.signal,
    timeout: opts.timeout,
    headers: {
      ...idempotencyHeaders(opts.idempotencyKey),
      ...requestIdHeaders(opts.requestId),
    },
  });
  const result: MutateResult = { ...body, requestId };
  if (opts.idempotencyKey !== undefined) {
    return { ...result, replayed };
  }
  return result;
}

/**
 * An insert-id reference, valid only as a batch step parameter value: the
 * adapter binds the referenced earlier step's insertId in its place.
 */
export interface InsertIdRef {
  $insertId: number;
}

/**
 * One batch step parameter value: a scalar, an array of scalars for an array
 * parameter, or an {@link InsertIdRef} to an earlier step's insert id.
 */
export type BatchParamValue = QueryParamValue | InsertIdRef;

/** Named parameter values of one batch step. */
export type BatchParams = Record<string, BatchParamValue>;

/** What a batch step must achieve, or the whole batch rolls back. */
export interface BatchExpect {
  /** the exact affected row count the step must report */
  affected: number;
}

/** One write step of a {@link batch} call. */
export interface BatchStep {
  /** write query name from the server allowlist */
  name: string;
  /** named client parameter values bound to :name placeholders */
  params?: BatchParams;
  /** optional expectation; a mismatch rolls the whole batch back (409 batch_failed) */
  expect?: BatchExpect;
}

/** Options for a batch call. */
export type BatchOptions = MutateOptions;

/**
 * batch runs 1 to 50 write steps in ONE database transaction: either every
 * step applies or none does (contract B.2.3). Every step must be a write query
 * on the same connection; the auth hook runs for every step before anything
 * executes. Resolves with one result per step, in order. A failure rejects
 * with a JsonAdapterError whose `step` names the failing step when the failure
 * is tied to one, and the transaction is rolled back. With `options.uploads`
 * the body also carries the claimed upload paths, marked claimed in the same
 * transaction (contract B.9).
 */
export async function batch(
  steps: BatchStep[],
  options?: BatchOptions,
): Promise<MutateResult[]> {
  const opts = options || {};
  const payload: { batch: BatchStep[]; uploads?: string[] } = { batch: steps };
  if (opts.uploads !== undefined) {
    payload.uploads = opts.uploads;
  }
  const { body, replayed, requestId } = await sendWithReplay<{
    results: MutateResult[];
  }>({
    method: 'POST',
    url: queryEndpoint(),
    body: JSON.stringify(payload),
    contentType: 'application/json; charset=utf-8',
    signal: opts.signal,
    timeout: opts.timeout,
    headers: {
      ...idempotencyHeaders(opts.idempotencyKey),
      ...requestIdHeaders(opts.requestId),
    },
  });
  const results = body.results.map((result) => ({ ...result, requestId }));
  if (opts.idempotencyKey !== undefined) {
    return results.map((result) => ({ ...result, replayed }));
  }
  return results;
}

/**
 * One entry of a {@link queryAll} batch read (contract B.2.6): shaped like
 * the read object of a body read. `name` is required; everything else is
 * optional with the same meaning as the GET read fields.
 */
export interface QueryAllEntry {
  /** read query name from the server allowlist */
  name: string;
  /** named client parameter values bound to :name placeholders */
  params?: QueryParams;
  /** dynamic conditions on this entry */
  filter?: Filter[];
  /** 1-based page number; paging happens only when page is present */
  page?: number;
  /** page size; meaningful only with page */
  size?: number;
  /**
   * Whether the adapter computes the total row count for a paged entry. The
   * default (`true`) keeps today's response; `false` skips the COUNT and
   * answers `page.hasMore` with no `total` (contract B.6). Meaningful only
   * with page.
   */
  total?: boolean;
  /**
   * Keyset paging cursor for this entry (contract B.6): `null` is the first
   * page, a cursor from an earlier response's `page.next` the next one. The
   * query must declare a keyset; `size` applies as in page paging.
   */
  after?: string | null;
}

/**
 * One batch-read entry result (contract B.2.6): the entry's HTTP status and
 * its body. On 200 the body is the read's success body — `data` rows, plus
 * the applied `page` envelope for a paged entry; on any other status it is
 * that entry's problem body.
 */
export interface QueryAllResult {
  /** the entry's HTTP status (200, or its problem status) */
  status: number;
  /** the entry's success body on 200; its problem body otherwise */
  body: {
    data?: unknown[];
    page?: Paged<unknown>['page'];
    [key: string]: unknown;
  };
}

/** Options for a batch read. */
export type QueryAllOptions = RequestOptions;

/**
 * queryAll runs 1 to 20 reads in one round trip (contract B.2.6). Entries
 * are independent: each is authorized, validated and run on its own, in
 * order, with no transaction across entries, and one entry failing does not
 * stop the others. Resolves with one result per entry, in order; a failed
 * entry's result carries that entry's problem body. Only a malformed
 * envelope (not 1 to 20 entries) rejects from the server; transport
 * failures reject with a JsonAdapterError as usual.
 */
export async function queryAll(
  entries: QueryAllEntry[],
  options?: QueryAllOptions,
): Promise<QueryAllResult[]> {
  const opts = options || {};
  const { body, requestId } = await sendWithReplay<{
    results: QueryAllResult[];
  }>({
    method: 'POST',
    url: queryEndpoint(),
    body: JSON.stringify({ reads: entries }),
    contentType: 'application/json; charset=utf-8',
    signal: opts.signal,
    timeout: opts.timeout,
    headers: requestIdHeaders(opts.requestId),
  });
  return body.results.map((result) => ({ ...result, requestId }));
}
