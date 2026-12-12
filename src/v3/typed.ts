import {
  type BatchExpect,
  batch as batchImpl,
  mutate as mutateImpl,
  type QueryAllEntry,
  type QueryAllResult,
  type QueryParams,
  queryAll as queryAllImpl,
  query as queryImpl,
  queryKeysetPages as queryKeysetPagesImpl,
  where as whereImpl,
} from './query';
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
 * The shape of a generated query table (see `json-adapter-gen-types`,
 * contract B.3.3): one entry per manifest query. A generated declaration
 * carries, per query, `kind`, the client parameter object type (server
 * parameters excluded — they never appear, so the client cannot send one),
 * `filters` (the union of allowed filter columns, or `never`), `keyset`
 * (whether the query declares cursor paging) and, for reads, `row` (the
 * declared row shape, or a record when the manifest declares none).
 *
 * This is the structural minimum the typed client below needs; a generated
 * table satisfies it exactly.
 *
 * One query entry of a generated table:
 */
export interface JsonAdapterQueryDef {
  readonly kind: 'read' | 'write';
  readonly params: object;
  readonly filters: string;
  readonly keyset: boolean;
  readonly row?: object;
}

/**
 * Any object whose values are {@link JsonAdapterQueryDef}s — a generated
 * `JsonAdapterQueries` interface satisfies it structurally, with no index
 * signature required of the generated file.
 */
export type JsonAdapterQueryTable = {
  readonly [name: string]: JsonAdapterQueryDef;
};

/** The row type a read of query `N` in table `Q` resolves with. */
export type TypedRow<
  Q extends { readonly [K in keyof Q]: JsonAdapterQueryDef },
  N extends keyof Q,
> = Q[N]['row'] extends object ? Q[N]['row'] : Record<string, unknown>;

/** The filter object a read of query `N` in table `Q` accepts. */
export type TypedFilter<
  Q extends { readonly [K in keyof Q]: JsonAdapterQueryDef },
  N extends keyof Q,
> = Filter & { column: Q[N]['filters'] };

/**
 * The typed client: `query`, `mutate`, `batch`, `queryAll`,
 * `queryKeysetPages` and `where`, each accepting only the query names (and
 * parameters, filters and columns) its table declares. Without a table
 * the untyped functions above behave and type exactly as today; this
 * wrapper changes no run-time behaviour (it calls them unchanged).
 */
export interface TypedJsonAdapter<
  Q extends { readonly [K in keyof Q]: JsonAdapterQueryDef },
> {
  /**
   * Runs a plain read of a declared read query and resolves with its rows
   * (typed when the manifest declares a `row` shape).
   */
  query<N extends keyof Q & string>(
    name: N & (Q[N]['kind'] extends 'read' ? unknown : never),
    params: Q[N]['params'],
    options?: QueryOptions & { page?: undefined; after?: undefined },
  ): Promise<TypedRow<Q, N>[]>;
  /** Runs a paged read and resolves with the rows and the page envelope. */
  query<N extends keyof Q & string>(
    name: N & (Q[N]['kind'] extends 'read' ? unknown : never),
    params: Q[N]['params'],
    options: QueryOptions & { page: number },
  ): Promise<Paged<TypedRow<Q, N>>>;
  /**
   * Runs a keyset-paged read (only on a query whose `keyset` is true) and
   * resolves with the rows and the keyset page envelope.
   */
  query<N extends keyof Q & string>(
    name: N & (Q[N]['keyset'] extends true ? unknown : never),
    params: Q[N]['params'],
    options: QueryOptions & { after: string | null },
  ): Promise<Paged<TypedRow<Q, N>>>;

  /** Runs a declared write query. */
  mutate<N extends keyof Q & string>(
    name: N & (Q[N]['kind'] extends 'write' ? unknown : never),
    params: Q[N]['params'],
    options?: MutateOptions,
  ): Promise<MutateResult>;

  /**
   * Runs 1 to 50 declared write steps in one transaction. A step's
   * parameters are its query's declared parameters (a scalar parameter
   * also accepts an `{ $insertId: k }` reference, exactly as untyped).
   */
  batch(
    steps: {
      [N in keyof Q & string]: Q[N]['kind'] extends 'write'
        ? {
            name: N;
            params: Q[N]['params'];
            expect?: BatchExpect;
          }
        : never;
    }[keyof Q & string][],
    options?: MutateOptions,
  ): Promise<MutateResult[]>;

  /**
   * Runs 1 to 20 declared reads in one round trip, each typed like
   * {@link query}: a read query name, its declared parameters, its
   * declared filter columns, and `after` only where the query declares a
   * keyset.
   */
  queryAll(
    entries: {
      [N in keyof Q & string]: Q[N]['kind'] extends 'read'
        ? {
            name: N;
            params: Q[N]['params'];
            filter?: TypedFilter<Q, N>[];
            page?: number;
            size?: number;
            total?: boolean;
          } & (Q[N]['keyset'] extends true
            ? { after?: string | null }
            : { after?: undefined })
        : never;
    }[keyof Q & string][],
    options?: RequestOptions,
  ): Promise<QueryAllResult[]>;

  /**
   * Walks a declared keyset read until `page.next` is null.
   */
  queryKeysetPages<N extends keyof Q & string>(
    name: N & (Q[N]['keyset'] extends true ? unknown : never),
    params: Q[N]['params'],
    options?: QueryOptions,
  ): Promise<TypedRow<Q, N>[][]>;

  /**
   * Builds one filter for a declared read query: only its declared filter
   * columns are accepted.
   */
  where<N extends keyof Q & string>(
    name: N & (Q[N]['filters'] extends never ? never : unknown),
    column: Q[N]['filters'],
    op: FilterOp,
    value: unknown,
  ): TypedFilter<Q, N>;
}

/**
 * Binds the untyped v3 functions to a generated query table
 * (`JsonAdapterQueries` from `json-adapter-gen-types`): the returned
 * client's `query`, `mutate`, `batch`, `queryAll` and `where` accept only
 * declared names, require declared parameters and reject unknown ones at
 * compile time, and type rows when the manifest declares a row shape.
 * Run-time behaviour is unchanged — every call issues exactly the request
 * the untyped function would.
 *
 * @example
 * ```ts
 * import { createTypedClient } from '@gracefullight/json-adapter';
 * import type { JsonAdapterQueries } from './queries.d.ts';
 *
 * const db = createTypedClient<JsonAdapterQueries>();
 * const users = await db.query('getUser', { id: 7 }); // typed rows
 * ```
 */
export function createTypedClient<
  Q extends { readonly [K in keyof Q]: JsonAdapterQueryDef },
>(): TypedJsonAdapter<Q> {
  const client = {
    query: ((
      name: string,
      params: QueryParams | undefined,
      options: QueryOptions | undefined,
    ) =>
      // One call through the implementation signature (the overloads
      // above are the public typing; the runtime body is this one).
      (
        queryImpl as (
          name: string,
          params?: QueryParams,
          options?: QueryOptions,
        ) => Promise<unknown>
      )(
        name,
        params,
        options,
      )) as unknown as TypedJsonAdapter<JsonAdapterQueryTable>['query'],
    mutate: ((name: string, params?: QueryParams, options?: MutateOptions) =>
      mutateImpl(
        name,
        params,
        options,
      )) as unknown as TypedJsonAdapter<JsonAdapterQueryTable>['mutate'],
    batch: ((steps: unknown, options?: MutateOptions) =>
      batchImpl(
        steps as never,
        options,
      )) as unknown as TypedJsonAdapter<JsonAdapterQueryTable>['batch'],
    queryAll: ((entries: unknown, options?: RequestOptions) =>
      queryAllImpl(
        entries as QueryAllEntry[],
        options,
      )) as unknown as TypedJsonAdapter<JsonAdapterQueryTable>['queryAll'],
    queryKeysetPages: ((
      name: string,
      params?: QueryParams,
      options?: QueryOptions,
    ) =>
      queryKeysetPagesImpl(
        name,
        params,
        options,
      )) as unknown as TypedJsonAdapter<JsonAdapterQueryTable>['queryKeysetPages'],
    where: ((_name: string, column: string, op: FilterOp, value: unknown) =>
      whereImpl(
        column,
        op,
        value,
      )) as unknown as TypedJsonAdapter<JsonAdapterQueryTable>['where'],
  };
  return client as unknown as TypedJsonAdapter<Q>;
}
