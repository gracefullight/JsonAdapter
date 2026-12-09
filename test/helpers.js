import { vi } from 'vitest';

/**
 * Re-imports the adapter module so every test starts with fresh internal
 * state (filter queue, promise session, debug mode).
 */
export async function freshDb() {
  vi.resetModules();
  return import('../src/index.js');
}

/**
 * Replaces global fetch with a recorder. Every call is pushed to `calls`
 * and a pending promise is pushed to `responses`, so tests decide when and
 * with which response each request settles.
 */
export function spyFetch() {
  const calls = [];
  const responses = [];
  globalThis.fetch = vi.fn((url, options) => {
    calls.push({ url: String(url), options: options || {} });
    return new Promise((resolve, reject) => {
      responses.push({ resolve, reject });
    });
  });
  return { calls, responses };
}

/** Builds a Response-like object for the fetch mock. */
export function jsonResponse(body, status = 200) {
  return {
    ok: status >= 200 && status < 300,
    status,
    statusText: status === 200 ? 'OK' : 'HTTP ' + status,
    json() {
      return Promise.resolve(body);
    },
  };
}

/** Builds a Response-like object whose json() fails, for parsererror tests. */
export function brokenJsonResponse(status = 200) {
  return {
    ok: status >= 200 && status < 300,
    status,
    statusText: status === 200 ? 'OK' : 'HTTP ' + status,
    json() {
      return Promise.reject(new SyntaxError('Unexpected token'));
    },
  };
}

/** Lets microtasks and timers settle before asserting on callbacks. */
export function flush() {
  return new Promise((resolve) => {
    setTimeout(resolve, 0);
  });
}

/** Reads the decoded query string of a captured fetch url. */
export function queryOf(url) {
  const query = String(url).split('?')[1] || '';
  return new URLSearchParams(query);
}
