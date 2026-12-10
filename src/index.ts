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
 */

import { request } from './request';
import { state } from './state';
import type { JaDeferred, JaParams } from './types';

export { debug, getLogLevel, log, setLogLevel } from './debug';
export { file } from './file';
export { fill } from './fill';
export { filter } from './filter';
export { format } from './format';
export { promise } from './promise';
export type { LogLevel } from './logger';
export type { JaDeferred, JaFilter, JaParams, JaUploadOptions } from './types';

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
