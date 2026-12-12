import { beforeEach, describe, expect, it, vi } from 'vitest';
import type * as JsonAdapter from '../src/index';
import type { JsonAdapterQueries } from './fixtures/queries.d.ts';

type Db = typeof JsonAdapter;

/**
 * The typed client (contract B.3.3) at run time: it delegates to the
 * untyped functions unchanged, so every wire request is byte-for-byte the
 * same. The compile-time refusals are in test/v3-typed.ts (checked by
 * `tsc`); this file proves the delegation with the generated queries
 * table from the shared manifest fixture.
 */

interface FetchMock {
  calls: { url: string; options: RequestInit }[];
  responses: {
    resolve: (value: Response) => void;
    reject: (reason: unknown) => void;
  }[];
}

async function freshDb(): Promise<Db> {
  vi.resetModules();
  return import('../src/index');
}

function spyFetch(): FetchMock {
  const calls: FetchMock['calls'] = [];
  const responses: FetchMock['responses'] = [];
  globalThis.fetch = vi.fn((url: RequestInfo | URL, options?: RequestInit) => {
    calls.push({ url: String(url), options: options || {} });
    return new Promise<Response>((resolve, reject) => {
      responses.push({ resolve, reject });
    });
  }) as unknown as typeof fetch;
  return { calls, responses };
}

function jsonResponse(body: unknown, status = 200): Response {
  return {
    ok: status >= 200 && status < 300,
    status,
    statusText: status === 200 ? 'OK' : 'HTTP ' + status,
    json: () => Promise.resolve(body),
  } as unknown as Response;
}

async function tick(): Promise<void> {
  for (let i = 0; i < 5; i++) {
    await Promise.resolve();
  }
}

function queryOf(url: string): URLSearchParams {
  return new URLSearchParams(String(url).split('?')[1] || '');
}

describe('typed client (generated table)', () => {
  let db: Db;
  let fetchMock: FetchMock;

  beforeEach(async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    db.configure({ endpoint: '/adapter/json_adapter.php' });
  });

  it('query issues the same GET as the untyped call', async () => {
    const typed = db.createTypedClient<JsonAdapterQueries>();
    const promise = typed.query('getUser', { id: 7 });
    await tick();
    expect(fetchMock.calls.length).toBe(1);
    expect(fetchMock.calls[0].options.method).toBe('GET');
    const query = queryOf(fetchMock.calls[0].url);
    expect(query.get('name')).toBe('getUser');
    expect(JSON.parse(query.get('params') || '{}')).toEqual({ id: 7 });
    fetchMock.responses[0].resolve(
      jsonResponse({
        data: [{ id: 7, name: 'Ada', age: 36, status: 'active' }],
      }),
    );
    const rows = await promise;
    expect(rows[0].name).toBe('Ada');
  });

  it('mutate issues the same POST as the untyped call', async () => {
    const typed = db.createTypedClient<JsonAdapterQueries>();
    const promise = typed.mutate('insertUser', {
      name: 'Ada',
      age: 36,
      status: 'active',
    });
    await tick();
    expect(fetchMock.calls[0].options.method).toBe('POST');
    expect(JSON.parse(String(fetchMock.calls[0].options.body))).toEqual({
      name: 'insertUser',
      params: { name: 'Ada', age: 36, status: 'active' },
    });
    fetchMock.responses[0].resolve(jsonResponse({ affected: 1, insertId: 9 }));
    await expect(promise).resolves.toMatchObject({ affected: 1, insertId: 9 });
  });

  it('batch and queryAll delegate unchanged; where builds the filter', async () => {
    const typed = db.createTypedClient<JsonAdapterQueries>();
    expect(typed.where('listUsers', 'age', 'gte', 18)).toEqual({
      column: 'age',
      op: 'gte',
      value: 18,
    });

    const batchPromise = typed.batch([
      {
        name: 'insertUser',
        params: { name: 'Ada', age: 36, status: 'active' },
      },
    ]);
    await tick();
    expect(JSON.parse(String(fetchMock.calls[0].options.body))).toEqual({
      batch: [
        {
          name: 'insertUser',
          params: { name: 'Ada', age: 36, status: 'active' },
        },
      ],
    });
    fetchMock.responses[0].resolve(
      jsonResponse({ results: [{ affected: 1 }] }),
    );
    await expect(batchPromise).resolves.toEqual([{ affected: 1 }]);

    const allPromise = typed.queryAll([
      { name: 'getUser', params: { id: 7 } },
      { name: 'listUsersKeyset', params: {}, after: null },
    ]);
    await tick();
    expect(JSON.parse(String(fetchMock.calls[1].options.body))).toEqual({
      reads: [
        { name: 'getUser', params: { id: 7 } },
        { name: 'listUsersKeyset', params: {}, after: null },
      ],
    });
    fetchMock.responses[1].resolve(
      jsonResponse({
        results: [
          { status: 200, body: { data: [] } },
          { status: 200, body: { data: [] } },
        ],
      }),
    );
    const results = await allPromise;
    expect(results.length).toBe(2);
  });
});
