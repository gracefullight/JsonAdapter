import { queryEndpoint } from './settings';
import { send } from './transport';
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
 * mutate runs a write query and resolves with the affected row count
 * (and the insert identity when the database reports one).
 */
export async function mutate(
  name: string,
  params?: QueryParams,
  options?: MutateOptions,
): Promise<MutateResult> {
  const opts = options || {};
  return send<MutateResult>({
    method: 'POST',
    url: queryEndpoint(),
    body: JSON.stringify({ name, params: params || {} }),
    contentType: 'application/json; charset=utf-8',
    signal: opts.signal,
    timeout: opts.timeout,
  });
}
