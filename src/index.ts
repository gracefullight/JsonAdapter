/**
 * JsonAdapter 2.0
 * EKShin (GracefulLight)
 *
 * A tiny database adapter for legacy frontends: query PHP, Classic ASP,
 * JSP and .NET backends from a single JavaScript file through the global
 * `db` namespace.
 *
 * v1.0     160918  initialize
 * v1.1     161012  db.format.innerJoin added
 * v1.1.1   161017  db.fill textarea callback support
 * v1.2     161019  connect to a specific db through options.host
 * v2.0     202612  jQuery is no longer required: fetch and native
 *                  promises are used internally, while requests keep the
 *                  jQuery-style .done/.fail/.always interface. ESM and
 *                  UMD builds with TypeScript declarations.
 * v3.0     202612  promise API speaking protocol v3: configure, query,
 *                  mutate, upload and JsonAdapterError beside the 2.x API.
 */

import { request } from './request';
import { state } from './state';
import type { JaDeferred, JaParams } from './types';

export { debug, getLogLevel, log, setLogLevel } from './debug';
export { file } from './file';
export { fill } from './fill';
export { filter } from './filter';
export { format } from './format';
export type { LogLevel } from './logger';
export { promise } from './promise';
export type { JaDeferred, JaFilter, JaParams, JaUploadOptions } from './types';
export type { ProblemDetails } from './v3/error';
export { JsonAdapterError } from './v3/error';
export type {
  BatchExpect,
  BatchOptions,
  BatchParams,
  BatchParamValue,
  BatchStep,
  InsertIdRef,
  QueryAllEntry,
  QueryAllOptions,
  QueryAllResult,
  QueryParams,
} from './v3/query';
export {
  batch,
  createIdempotencyKey,
  mutate,
  query,
  queryAll,
  queryKeysetPages,
  where,
} from './v3/query';
export { configure } from './v3/settings';
export type {
  JsonAdapterQueryDef,
  JsonAdapterQueryTable,
  TypedFilter,
  TypedJsonAdapter,
  TypedRow,
} from './v3/typed';
export { createTypedClient } from './v3/typed';
export type {
  Filter,
  FilterOp,
  JsonAdapterHeaders,
  JsonAdapterOptions,
  JsonAdapterSettings,
  MutateOptions,
  MutateResult,
  Page,
  Paged,
  QueryOptions,
  RequestOptions,
  UploadOptions,
  UploadResult,
} from './v3/types';
export { upload } from './v3/upload';

/**
 * Runs a SELECT query through the 2.x (protocol v2) wire format.
 * @deprecated Use {@link query} (v3) instead.
 */
export function get(p: JaParams, url?: string): JaDeferred {
  const params = url
    ? p
    : {
        ja_host: p.host,
        ja_type: p.type === 'custom' ? 'getDBCust' : 'getDBFunc',
        ja_name: p.name,
        ja_param: p.param,
        ja_paging: p.paging,
        ja_decode: typeof p.decode === 'boolean' ? p.decode : undefined,
        ja_filter: state.filterArray.length > 0 ? state.filterArray : undefined,
      };
  if (!url && state.filterArray.length > 0) {
    state.filterArray = [];
  }
  return request('get', params, url);
}

/**
 * Runs an INSERT query through the 2.x (protocol v2) wire format.
 * @deprecated Use {@link mutate} (v3) with a write query instead.
 */
export function post(p: JaParams, url?: string): JaDeferred {
  const params = url
    ? p
    : {
        ja_host: p.host,
        ja_type: 'setDBFunc',
        ja_name: p.name,
        ja_param: p.param,
      };
  return request('post', params, url);
}

/**
 * Runs an UPDATE query through the 2.x (protocol v2) wire format.
 * @deprecated Use {@link mutate} (v3) with a write query instead.
 */
export function put(p: JaParams, url?: string): JaDeferred {
  const params = url
    ? p
    : {
        ja_host: p.host,
        ja_type: 'setDBFunc',
        ja_name: p.name,
        ja_param: p.param,
        ja_filter: state.filterArray.length > 0 ? state.filterArray : undefined,
      };
  if (!url && state.filterArray.length > 0) {
    state.filterArray = [];
  }
  return request('put', params, url);
}

/**
 * Runs a DELETE query through the 2.x (protocol v2) wire format.
 * @deprecated Use {@link mutate} (v3) with a write query instead.
 */
function del(p: JaParams, url?: string): JaDeferred {
  const params = url
    ? p
    : {
        ja_host: p.host,
        ja_type: 'setDBFunc',
        ja_name: p.name,
        ja_param: p.param,
        ja_filter: state.filterArray.length > 0 ? state.filterArray : undefined,
      };
  if (!url && state.filterArray.length > 0) {
    state.filterArray = [];
  }
  return request('delete', params, url);
}

export { del as delete };
