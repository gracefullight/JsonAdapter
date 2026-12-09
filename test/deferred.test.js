import { beforeEach, describe, expect, it, vi } from 'vitest';
import { flush, freshDb, jsonResponse, spyFetch } from './helpers.js';

let db;
let fetchMock;

beforeEach(async () => {
  db = await freshDb();
  fetchMock = spyFetch();
});

const aRequest = () => {
  const request = db.get({ host: 'h', name: 'n', param: [] });
  return {
    request,
    settle: () => fetchMock.responses.at(-1).resolve(jsonResponse({ code: 1 })),
  };
};

describe('deferred compatibility wrapper', () => {
  it('supports .done for success handlers', async () => {
    const { request, settle } = aRequest();
    const callback = vi.fn();
    request.done(callback);
    settle();
    await flush();
    expect(callback).toHaveBeenCalledWith(
      { code: 1 },
      'success',
      expect.anything(),
    );
  });

  it('supports .fail for rejection handlers', async () => {
    const request = db.get({ host: 'h', name: 'n', param: [] });
    const callback = vi.fn();
    request.fail(callback);
    fetchMock.responses[0].resolve(jsonResponse({ message: 'boom' }, 500));
    await flush();
    expect(callback).toHaveBeenCalledWith(expect.anything(), 'error', null);
  });

  it('supports .always on both outcomes', async () => {
    const success = vi.fn();
    const failure = vi.fn();

    const first = db.get({ host: 'h', name: 'n', param: [] });
    first.always(success);
    fetchMock.responses[0].resolve(jsonResponse({ code: 1 }));

    const second = db.get({ host: 'h', name: 'n2', param: [] });
    second.always(failure);
    fetchMock.responses[1].resolve(jsonResponse({}, 404));

    await flush();
    expect(success).toHaveBeenCalledTimes(1);
    expect(failure).toHaveBeenCalledTimes(1);
  });

  it('is chainable for done/fail/always', async () => {
    const { request, settle } = aRequest();
    const seen = [];
    const result = request
      .done((data) => seen.push('done:' + data.code))
      .fail(() => seen.push('fail'))
      .always(() => seen.push('always'));
    settle();
    await flush();
    expect(seen).toEqual(['done:1', 'always']);
    expect(result.state()).toBe('resolved');
  });

  it('reports state transitions', async () => {
    const { request, settle } = aRequest();
    expect(request.state()).toBe('pending');
    settle();
    await flush();
    expect(request.state()).toBe('resolved');
  });

  it('returns itself from .promise()', async () => {
    const { request } = aRequest();
    expect(request.promise()).toBe(request);
  });

  it('silences rejections when only .done is attached', async () => {
    const request = db.get({ host: 'h', name: 'n', param: [] });
    request.done(() => {});
    fetchMock.responses[0].reject(new TypeError('Failed to fetch'));
    await flush();
  });

  it('supports .then chaining with transformed values', async () => {
    const { request, settle } = aRequest();
    const outcome = request.then((data) => data.code * 2);
    settle();
    const value = await new Promise((resolve) =>
      outcome.then((v) => resolve(v)),
    );
    expect(value).toBe(2);
  });

  it('supports await on requests', async () => {
    const { request, settle } = aRequest();
    const pending = request;
    settle();
    const data = await pending;
    expect(data).toEqual({ code: 1 });
  });

  it('supports .finally', async () => {
    const { request, settle } = aRequest();
    const seen = vi.fn();
    const outcome = request.finally(seen);
    settle();
    await new Promise((resolve) => outcome.then(() => resolve()));
    expect(seen).toHaveBeenCalledTimes(1);
  });

  it('passes the error triple to .catch and reports a rejected state', async () => {
    const request = db.get({ host: 'h', name: 'n', param: [] });
    const failure = new Promise((resolve) => {
      request.catch((response, status, cause) =>
        resolve({ response, status, cause }),
      );
    });
    fetchMock.responses[0].resolve(jsonResponse({ message: 'boom' }, 500));

    await expect(failure).resolves.toMatchObject({
      response: { ok: false, status: 500 },
      status: 'error',
      cause: null,
    });
    expect(request.state()).toBe('rejected');
  });

  it('combines several requests like $.when', async () => {
    const first = db.get({ host: 'h', name: 'a', param: [] });
    const second = db.get({ host: 'h', name: 'b', param: [] });

    const outcome = new Promise((resolve) => {
      db.promise.set([first, second]);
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
});
