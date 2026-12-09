import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { vi } from 'vitest';
import $ from 'jquery';

const SOURCE = readFileSync(resolve(process.cwd(), 'json_adapter.js'), 'utf8');

/**
 * Evaluates the adapter source in the jsdom window, like a classic
 * <script> tag would, and returns the global `db` namespace.
 */
export function freshDb() {
  delete window.db;
  window.eval(SOURCE);
  return window.db;
}

/**
 * Replaces $.ajax with a recorder. Every call is pushed to `calls` and a
 * fresh jQuery Deferred (also pushed to `deferreds`) is returned, so tests
 * decide when and with which arguments each request resolves.
 */
export function spyAjax() {
  const calls = [];
  const deferreds = [];
  $.ajax = vi.fn((settings) => {
    calls.push(settings);
    const d = $.Deferred();
    deferreds.push(d);
    return d.promise();
  });
  return { calls, deferreds };
}

/** Flushes jQuery's asynchronously fired deferred callbacks. */
export function flush() {
  return new Promise((resolve) => {
    setTimeout(resolve, 0);
  });
}
