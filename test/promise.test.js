import { beforeEach, describe, expect, it } from 'vitest';
import { flush, freshDb, jsonResponse, spyFetch } from './helpers.js';

let db;
let fetchMock;

beforeEach(async () => {
  db = await freshDb();
  fetchMock = spyFetch();
});

const request = (name) => db.get({ host: 'h', name, param: [] });

describe('db.promise', () => {
  it('collects multiple requests and reports success', async () => {
    db.promise.start();
    request('a');
    request('b');

    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve({
          ok: db.promise.result(arguments),
          parsed: db.promise.result(arguments, true),
        });
      });
    });

    fetchMock.responses[0].resolve(jsonResponse({ code: 1 }));
    fetchMock.responses[1].resolve(jsonResponse({ code: 2 }));

    const { ok, parsed } = await outcome;
    expect(ok).toBe(true);
    expect(parsed).toEqual([{ code: 1 }, { code: 2 }]);
  });

  it('unwraps a single request', async () => {
    db.promise.start();
    request('a');

    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve({
          ok: db.promise.result(arguments),
          parsed: db.promise.result(arguments, true),
        });
      });
    });

    fetchMock.responses[0].resolve(jsonResponse({ code: 9 }));

    const { ok, parsed } = await outcome;
    expect(ok).toBe(true);
    expect(parsed).toEqual([{ code: 9 }]);
  });

  it('reports failure when a response has no code', async () => {
    db.promise.start();
    request('a');
    request('b');

    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve(db.promise.result(arguments));
      });
    });

    fetchMock.responses[0].resolve(jsonResponse({ code: 1 }));
    fetchMock.responses[1].resolve(jsonResponse({}));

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
    let resolveFirst;
    let resolveSecond;
    const first = new Promise((resolve) => {
      resolveFirst = resolve;
    });
    const second = new Promise((resolve) => {
      resolveSecond = resolve;
    });
    db.promise.set([first, second]);

    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve(db.promise.result(arguments));
      });
    });

    resolveFirst({ code: 1 });
    resolveSecond({ code: 2 });

    await expect(outcome).resolves.toBe(true);
  });

  it('keeps collecting requests until end is called', async () => {
    db.promise.start();
    request('a');
    request('b');
    db.promise.end();
    const afterEnd = request('c');
    expect(afterEnd).toBeDefined();
    fetchMock.responses[2].resolve(jsonResponse({ code: 3 }));
    await flush();
  });

  it('does not leak requests from a previous session into the next one', async () => {
    db.promise.start();
    request('a');
    request('b');
    db.promise.end();

    // second session: the user forgot start(), one request is collected
    request('c');
    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve(db.promise.result(arguments));
      });
    });

    fetchMock.responses[2].resolve(jsonResponse({ code: 3 }));

    await expect(outcome).resolves.toBe(true);
  });

  it('resets the collected count on start', async () => {
    db.promise.start();
    request('a');
    db.promise.end();

    db.promise.start();
    request('b');
    const outcome = new Promise((resolve) => {
      db.promise.end().then(function () {
        resolve(db.promise.result(arguments, true));
      });
    });

    fetchMock.responses[1].resolve(jsonResponse({ code: 5 }));

    await expect(outcome).resolves.toEqual([{ code: 5 }]);
  });
});
