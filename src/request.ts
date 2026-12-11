import { path } from './adapter-path';
import { jaError, wrap } from './deferred';
import { logAt } from './logger';
import { buildQueryParam } from './query-string';
import { state } from './state';
import type { JaDeferred } from './types';

/**
 * request performs the actual call and returns a jQuery-style deferred.
 */
export function request(
  method: string,
  params: unknown,
  url?: string,
): JaDeferred {
  logAt('debug', 'JsonAdapter::' + method);
  logAt('debug', params);

  let target = url || path;
  const settings: RequestInit & { headers: Record<string, string> } = {
    method: method,
    headers: {
      'content-type': 'application/json; charset=UTF-8',
      // The 2.x API speaks protocol v2; the server now defaults to v3, so
      // every legacy request has to name its protocol explicitly.
      'X-JA-Version': '2',
      'x-ja-callfrom':
        typeof document !== 'undefined' && document.location
          ? document.location.href
          : '',
      'x-ja-calltime': String(Math.round(new Date().getTime() / 1000)),
      'cache-control': 'no-cache',
    },
  };

  if (method === 'get') {
    const query = buildQueryParam(params);
    if (query) {
      target += (target.indexOf('?') === -1 ? '?' : '&') + query;
    }
  } else {
    settings.body = JSON.stringify(params);
  }

  const native = fetch(target, settings)
    .then((response) => {
      if (!response.ok) {
        throw jaError(response, 'error', null);
      }
      return response
        .json()
        .catch(() => {
          throw jaError(response, 'parsererror', null);
        })
        .then((data) => {
          return { jaArgs: [data, 'success', response] as unknown[] };
        });
    })
    .catch((error: unknown) => {
      if (
        error &&
        typeof error === 'object' &&
        Array.isArray((error as { jaArgs?: unknown[] }).jaArgs)
      ) {
        throw error;
      }
      throw jaError(null, 'error', error);
    });

  if (state.promiseMode) {
    state.promiseArray.push(wrap(native));
  }

  return wrap(native);
}
