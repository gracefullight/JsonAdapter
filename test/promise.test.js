import { beforeEach, describe, expect, it } from 'vitest';
import $ from 'jquery';
import { freshDb, spyAjax } from './helpers.js';

let db;
let ajax;

beforeEach(() => {
  db = freshDb();
  ajax = spyAjax();
});

describe('db.promise', () => {
  it('collects multiple requests and reports success', async () => {
    db.promise.start();
    db.get({ host: 'h', name: 'a', param: [] });
    db.get({ host: 'h', name: 'b', param: [] });

    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve({ ok: db.promise.result(arguments), parsed: db.promise.result(arguments, true) });
      });
    });

    ajax.deferreds[0].resolve({ code: 1 }, 'success', {});
    ajax.deferreds[1].resolve({ code: 2 }, 'success', {});

    const { ok, parsed } = await outcome;
    expect(ok).toBe(true);
    expect(parsed).toEqual([{ code: 1 }, { code: 2 }]);
  });

  it('unwraps a single request', async () => {
    db.promise.start();
    db.get({ host: 'h', name: 'a', param: [] });

    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve({ ok: db.promise.result(arguments), parsed: db.promise.result(arguments, true) });
      });
    });

    ajax.deferreds[0].resolve({ code: 9 }, 'success', {});

    const { ok, parsed } = await outcome;
    expect(ok).toBe(true);
    expect(parsed).toEqual([{ code: 9 }]);
  });

  it('reports failure when a response has no code', async () => {
    db.promise.start();
    db.get({ host: 'h', name: 'a', param: [] });
    db.get({ host: 'h', name: 'b', param: [] });

    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve(db.promise.result(arguments));
      });
    });

    ajax.deferreds[0].resolve({ code: 1 }, 'success', {});
    ajax.deferreds[1].resolve({}, 'success', {});

    await expect(outcome).resolves.toBe(false);
  });

  it('resolves immediately when no requests were collected', async () => {
    db.promise.start();
    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve(db.promise.result(arguments));
      });
    });
    await expect(outcome).resolves.toBe(true);
  });

  it('accepts a custom promise array via set', async () => {
    const d1 = $.Deferred();
    const d2 = $.Deferred();
    db.promise.set([d1.promise(), d2.promise()]);

    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve(db.promise.result(arguments));
      });
    });

    d1.resolve({ code: 1 }, 'success', {});
    d2.resolve({ code: 2 }, 'success', {});

    await expect(outcome).resolves.toBe(true);
  });

  it('keeps collecting requests until end is called', () => {
    db.promise.start();
    db.get({ host: 'h', name: 'a', param: [] });
    db.get({ host: 'h', name: 'b', param: [] });
    db.promise.end();
    const afterEnd = db.get({ host: 'h', name: 'c', param: [] });
    expect(afterEnd).toBeDefined();
  });

  it('does not leak requests from a previous session into the next one', async () => {
    db.promise.start();
    db.get({ host: 'h', name: 'a', param: [] });
    db.get({ host: 'h', name: 'b', param: [] });
    db.promise.end();

    // second session: the user forgot start(), one request is collected
    db.get({ host: 'h', name: 'c', param: [] });
    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve(db.promise.result(arguments));
      });
    });

    ajax.deferreds[2].resolve({ code: 3 }, 'success', {});

    await expect(outcome).resolves.toBe(true);
  });

  it('resets the collected count on start', async () => {
    db.promise.start();
    db.get({ host: 'h', name: 'a', param: [] });
    db.promise.end();

    db.promise.start();
    db.get({ host: 'h', name: 'b', param: [] });
    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve(db.promise.result(arguments, true));
      });
    });

    ajax.deferreds[1].resolve({ code: 5 }, 'success', {});

    await expect(outcome).resolves.toEqual([{ code: 5 }]);
  });
});
