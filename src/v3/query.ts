import { queryEndpoint } from './settings';
import { send, sendWithReplay } from './transport';
import type {
  Filter,
  FilterOp,
  MutateOptions,
  MutateResult,
  Paged,
  QueryOptions,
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
export async function query<T = Record<string, unknown>>(
  name: string,
  params?: QueryParams,
  options?: QueryOptions,
): Promise<T[] | Paged<T>> {
  const opts = options || {};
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

  const body = await send<{ data: T[]; page?: Paged<T>['page'] }>({
    method: 'GET',
    url,
    signal: opts.signal,
    timeout: opts.timeout,
  });
  if (opts.page !== undefined) {
    return { data: body.data, page: body.page as Paged<T>['page'] };
  }
  return body.data;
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
 */
export async function mutate(
  name: string,
  params?: QueryParams,
  options?: MutateOptions,
): Promise<MutateResult> {
  const opts = options || {};
  const { body, replayed } = await sendWithReplay<MutateResult>({
    method: 'POST',
    url: queryEndpoint(),
    body: JSON.stringify({ name, params: params || {} }),
    contentType: 'application/json; charset=utf-8',
    signal: opts.signal,
    timeout: opts.timeout,
    headers: idempotencyHeaders(opts.idempotencyKey),
  });
  if (opts.idempotencyKey !== undefined) {
    return { ...body, replayed };
  }
  return body;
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
 * is tied to one, and the transaction is rolled back.
 */
export async function batch(
  steps: BatchStep[],
  options?: BatchOptions,
): Promise<MutateResult[]> {
  const opts = options || {};
  const { body, replayed } = await sendWithReplay<{ results: MutateResult[] }>({
    method: 'POST',
    url: queryEndpoint(),
    body: JSON.stringify({ batch: steps }),
    contentType: 'application/json; charset=utf-8',
    signal: opts.signal,
    timeout: opts.timeout,
    headers: idempotencyHeaders(opts.idempotencyKey),
  });
  if (opts.idempotencyKey !== undefined) {
    return body.results.map((result) => ({ ...result, replayed }));
  }
  return body.results;
}
