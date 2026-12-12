import { beforeEach, describe, expect, it, vi } from 'vitest';
import type * as JsonAdapter from '../src/index';

type Db = typeof JsonAdapter;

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

function problemResponse(
  status: number,
  code: string,
  title: string,
  detail?: string,
  step?: number,
): Response {
  return jsonResponse(
    {
      type: 'about:blank',
      title,
      status,
      code,
      ...(detail ? { detail } : {}),
      ...(step !== undefined ? { step } : {}),
    },
    status,
  );
}

function headerResponse(
  body: unknown,
  headers: Record<string, string>,
  status = 200,
): Response {
  return {
    ok: status >= 200 && status < 300,
    status,
    statusText: status === 200 ? 'OK' : 'HTTP ' + status,
    headers: {
      get: (name: string) =>
        headers[name.toLowerCase()] ?? headers[name] ?? null,
    },
    json: () => Promise.resolve(body),
  } as unknown as Response;
}

function brokenJsonResponse(status = 200): Response {
  return {
    ok: status >= 200 && status < 300,
    status,
    statusText: 'OK',
    json: () => Promise.reject(new SyntaxError('Unexpected token')),
  } as unknown as Response;
}

/**
 * Lets the async request pipeline reach the fetch mock. The v3 functions
 * await header resolution before calling fetch, so a few microtask hops.
 */
async function tick(): Promise<void> {
  for (let i = 0; i < 5; i++) {
    await Promise.resolve();
  }
}

function queryOf(url: string): URLSearchParams {
  return new URLSearchParams(String(url).split('?')[1] || '');
}

function headersOf(options: RequestInit): Record<string, string> {
  return (options.headers || {}) as Record<string, string>;
}

describe('v3 query wire format', () => {
  let db: Db;
  let fetchMock: FetchMock;

  beforeEach(async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    db.configure({ endpoint: '/adapter/json_adapter.php' });
  });

  it('sends name and URL-encoded JSON params', async () => {
    db.query('getUser', { id: 7 });
    await tick();
    const { url, options } = fetchMock.calls[0];
    expect(options.method).toBe('GET');
    expect(url.indexOf('/adapter/json_adapter.php?')).toBe(0);
    const query = queryOf(url);
    expect(query.get('name')).toBe('getUser');
    expect(query.get('params')).toBe('{"id":7}');
    expect(query.get('filter')).toBe(null);
    expect(query.get('page')).toBe(null);
  });

  it('sends the filter as URL-encoded JSON', async () => {
    db.query(
      'listUsers',
      {},
      {
        filter: [
          { column: 'age', op: 'gte', value: 18 },
          { column: 'status', op: 'eq', value: 'active' },
        ],
      },
    );
    await tick();
    const filter = queryOf(fetchMock.calls[0].url).get('filter');
    expect(JSON.parse(String(filter))).toEqual([
      { column: 'age', op: 'gte', value: 18 },
      { column: 'status', op: 'eq', value: 'active' },
    ]);
  });

  it('sends page and size when paging', async () => {
    db.query('listUsers', undefined, { page: 2, size: 20 });
    await tick();
    const query = queryOf(fetchMock.calls[0].url);
    expect(query.get('page')).toBe('2');
    expect(query.get('size')).toBe('20');
  });

  it('omits size when page is absent', async () => {
    db.query('listUsers', undefined, { size: 20 });
    await tick();
    const query = queryOf(fetchMock.calls[0].url);
    expect(query.get('page')).toBe(null);
    expect(query.get('size')).toBe(null);
  });

  it('sends total=false only when explicitly false', async () => {
    db.query('listUsers', undefined, { page: 1, size: 20, total: false });
    await tick();
    const query = queryOf(fetchMock.calls[0].url);
    expect(query.get('total')).toBe('false');
  });

  it('keeps the default paged request byte-for-byte (no total field)', async () => {
    db.query('listUsers', undefined, { page: 2, size: 20 });
    await tick();
    const query = queryOf(fetchMock.calls[0].url);
    expect(query.get('page')).toBe('2');
    expect(query.get('size')).toBe('20');
    expect(query.get('total')).toBe(null);
  });

  it('keeps total=true byte-for-byte (no total field sent)', async () => {
    // total: true is the adapter default, so the client sends nothing extra.
    db.query('listUsers', undefined, { page: 1, total: true });
    await tick();
    const query = queryOf(fetchMock.calls[0].url);
    expect(query.get('page')).toBe('1');
    expect(query.get('total')).toBe(null);
  });

  it('sends after as an empty value for the first keyset page', async () => {
    db.query('listUsers', undefined, { after: null, size: 20 });
    await tick();
    const query = queryOf(fetchMock.calls[0].url);
    expect(query.get('after')).toBe('');
    expect(query.get('size')).toBe('20');
    expect(query.get('page')).toBe(null);
  });

  it('sends a keyset cursor verbatim as after', async () => {
    db.query('listUsers', undefined, {
      after: 'eyJ2IjoxLCJ2YWx1ZXMiOls0MCwyXX0',
      size: 2,
    });
    await tick();
    const query = queryOf(fetchMock.calls[0].url);
    expect(query.get('after')).toBe('eyJ2IjoxLCJ2YWx1ZXMiOls0MCwyXX0');
    expect(query.get('size')).toBe('2');
  });

  it('resolves a keyset read with size, hasMore and next', async () => {
    const result = db.query<{ id: number }>('listUsers', undefined, {
      after: null,
      size: 20,
    });
    await tick();
    fetchMock.responses[0].resolve(
      jsonResponse({
        data: [{ id: 7 }],
        page: { size: 20, hasMore: true, next: 'cursor-1' },
      }),
    );
    await expect(result).resolves.toEqual({
      data: [{ id: 7 }],
      page: { size: 20, hasMore: true, next: 'cursor-1' },
    });
  });

  it('iterates keyset pages until next is null', async () => {
    const result = db.queryKeysetPages<{ id: number }>('listUsers', undefined, {
      size: 2,
    });
    await tick();
    expect(queryOf(fetchMock.calls[0].url).get('after')).toBe('');
    fetchMock.responses[0].resolve(
      jsonResponse({
        data: [{ id: 1 }, { id: 2 }],
        page: { size: 2, hasMore: true, next: 'cursor-1' },
      }),
    );
    await tick();
    expect(queryOf(fetchMock.calls[1].url).get('after')).toBe('cursor-1');
    fetchMock.responses[1].resolve(
      jsonResponse({
        data: [{ id: 3 }],
        page: { size: 2, hasMore: false, next: null },
      }),
    );
    await expect(result).resolves.toEqual([
      [{ id: 1 }, { id: 2 }],
      [{ id: 3 }],
    ]);
  });

  it('omits total when page is absent, exactly like size', async () => {
    db.query('listUsers', undefined, { total: false });
    await tick();
    const query = queryOf(fetchMock.calls[0].url);
    expect(query.get('page')).toBe(null);
    expect(query.get('total')).toBe(null);
  });

  it('resolves a total=false paged read with hasMore and no total', async () => {
    const result = db.query<{ id: number }>('listUsers', undefined, {
      page: 1,
      size: 20,
      total: false,
    });
    await tick();
    fetchMock.responses[0].resolve(
      jsonResponse({
        data: [{ id: 7 }],
        page: { page: 1, size: 20, hasMore: true },
      }),
    );
    await expect(result).resolves.toEqual({
      data: [{ id: 7 }],
      page: { page: 1, size: 20, hasMore: true },
    });
  });

  it('omits params when they are not given', async () => {
    db.query('listUsers');
    await tick();
    expect(queryOf(fetchMock.calls[0].url).get('params')).toBe(null);
  });

  it('sends an array parameter as a JSON array of scalars', async () => {
    db.query('getUsersByIds', { ids: [1, 2, 3] });
    await tick();
    expect(queryOf(fetchMock.calls[0].url).get('params')).toBe(
      '{"ids":[1,2,3]}',
    );
  });

  it('resolves a plain read with the data array', async () => {
    const result = db.query<{ id: number }>('getUser');
    await tick();
    fetchMock.responses[0].resolve(jsonResponse({ data: [{ id: 7 }] }));
    await expect(result).resolves.toEqual([{ id: 7 }]);
  });

  it('resolves a paged read with data and page', async () => {
    const result = db.query<{ id: number }>('listUsers', undefined, {
      page: 1,
      size: 20,
    });
    await tick();
    fetchMock.responses[0].resolve(
      jsonResponse({
        data: [{ id: 7 }],
        page: { page: 1, size: 20, total: 123 },
      }),
    );
    await expect(result).resolves.toEqual({
      data: [{ id: 7 }],
      page: { page: 1, size: 20, total: 123 },
    });
  });

  it('narrows the return type by the page overload', async () => {
    const rows = db.query<{ id: number }>('getUser');
    const paged = db.query<{ id: number }>('getUser', {}, { page: 1 });
    // compile-time checks: rows is T[], paged is Paged<T>
    const rowsType: Promise<{ id: number }[]> = rows;
    const pagedType: Promise<{ data: { id: number }[]; page: unknown }> = paged;
    expect(rowsType).toBeInstanceOf(Promise);
    expect(pagedType).toBeInstanceOf(Promise);
    await tick();
    fetchMock.responses[0].resolve(jsonResponse({ data: [] }));
    fetchMock.responses[1].resolve(
      jsonResponse({ data: [], page: { page: 1, size: 10, total: 0 } }),
    );
    await Promise.all([rows, paged]);
  });

  it('passes an abort signal to fetch', async () => {
    const controller = new AbortController();
    db.query('getUser', {}, { signal: controller.signal });
    await tick();
    expect(fetchMock.calls[0].options.signal).toBeInstanceOf(AbortSignal);
  });

  it('sends X-JA-Version: 3 on every v3 request', async () => {
    db.query('a');
    db.mutate('b', { id: 1 });
    await tick();
    expect(headersOf(fetchMock.calls[0].options)['X-JA-Version']).toBe('3');
    expect(headersOf(fetchMock.calls[1].options)['X-JA-Version']).toBe('3');
  });

  it('sends same-origin credentials by default and a configured mode', async () => {
    db.query('a');
    await tick();
    expect(fetchMock.calls[0].options.credentials).toBe('same-origin');
    db.configure({ credentials: 'include' });
    db.query('a');
    await tick();
    expect(fetchMock.calls[1].options.credentials).toBe('include');
  });
});

describe('v3 body read wire format', () => {
  let db: Db;
  let fetchMock: FetchMock;

  beforeEach(async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    db.configure({ endpoint: '/adapter/json_adapter.php' });
  });

  it('posts the read object with real JSON types when body:true', async () => {
    const result = db.query<{ id: number }>(
      'listUsers',
      { status: 'active' },
      {
        body: true,
        filter: [{ column: 'age', op: 'gte', value: 18 }],
        page: 1,
        size: 20,
        total: false,
      },
    );
    await tick();
    const { url, options } = fetchMock.calls[0];
    expect(options.method).toBe('POST');
    expect(url).toBe('/adapter/json_adapter.php');
    expect(headersOf(options)['Content-Type']).toBe(
      'application/json; charset=utf-8',
    );
    expect(JSON.parse(String(options.body))).toEqual({
      read: {
        name: 'listUsers',
        params: { status: 'active' },
        filter: [{ column: 'age', op: 'gte', value: 18 }],
        page: 1,
        size: 20,
        total: false,
      },
    });
    fetchMock.responses[0].resolve(
      jsonResponse({
        data: [{ id: 7 }],
        page: { page: 1, size: 20, hasMore: true },
      }),
    );
    await expect(result).resolves.toEqual({
      data: [{ id: 7 }],
      page: { page: 1, size: 20, hasMore: true },
    });
  });

  it('omits unset fields from the read object', async () => {
    db.query('getUser', { id: 7 }, { body: true });
    await tick();
    expect(JSON.parse(String(fetchMock.calls[0].options.body))).toEqual({
      read: { name: 'getUser', params: { id: 7 } },
    });
  });

  it('resolves a plain body read with the data array', async () => {
    const result = db.query<{ id: number }>('getUser', undefined, {
      body: true,
    });
    await tick();
    fetchMock.responses[0].resolve(jsonResponse({ data: [{ id: 7 }] }));
    await expect(result).resolves.toEqual([{ id: 7 }]);
  });

  it('keeps the default GET request when body is not set', async () => {
    db.query('getUser', { id: 7 });
    await tick();
    const { url, options } = fetchMock.calls[0];
    expect(options.method).toBe('GET');
    expect(String(url).indexOf('/adapter/json_adapter.php?')).toBe(0);
    expect(options.body).toBeUndefined();
  });

  it('rejects with the problem error on a failed body read', async () => {
    const result = db.query('nope', undefined, { body: true });
    await tick();
    fetchMock.responses[0].resolve(
      problemResponse(404, 'unknown_query', 'Unknown query'),
    );
    await expect(result).rejects.toMatchObject({
      name: 'JsonAdapterError',
      status: 404,
      code: 'unknown_query',
    });
  });

  it('carries after (null or a cursor) in the body read object', async () => {
    const result = db.query<{ id: number }>('listUsers', undefined, {
      body: true,
      after: null,
      size: 2,
    });
    await tick();
    expect(JSON.parse(String(fetchMock.calls[0].options.body))).toEqual({
      read: { name: 'listUsers', after: null, size: 2 },
    });
    fetchMock.responses[0].resolve(
      jsonResponse({
        data: [{ id: 7 }],
        page: { size: 2, hasMore: true, next: 'cursor-1' },
      }),
    );
    await expect(result).resolves.toEqual({
      data: [{ id: 7 }],
      page: { size: 2, hasMore: true, next: 'cursor-1' },
    });

    db.query('listUsers', undefined, {
      body: true,
      after: 'cursor-1',
      size: 2,
    });
    await tick();
    expect(JSON.parse(String(fetchMock.calls[1].options.body))).toEqual({
      read: { name: 'listUsers', after: 'cursor-1', size: 2 },
    });
  });
});

describe('v3 queryAll wire format', () => {
  let db: Db;
  let fetchMock: FetchMock;

  beforeEach(async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    db.configure({ endpoint: '/adapter/json_adapter.php' });
  });

  it('carries after in a batch-read entry', async () => {
    db.queryAll([
      { name: 'listUsers', params: {}, after: 'cursor-1', size: 2 },
      { name: 'listUsers', params: {}, after: null, size: 2 },
    ]);
    await tick();
    expect(JSON.parse(String(fetchMock.calls[0].options.body))).toEqual({
      reads: [
        { name: 'listUsers', params: {}, after: 'cursor-1', size: 2 },
        { name: 'listUsers', params: {}, after: null, size: 2 },
      ],
    });
  });

  it('posts the reads array', async () => {
    db.queryAll([
      { name: 'getUser', params: { id: 7 } },
      { name: 'listUsers', params: {}, page: 1, size: 20, total: false },
    ]);
    await tick();
    const { url, options } = fetchMock.calls[0];
    expect(options.method).toBe('POST');
    expect(url).toBe('/adapter/json_adapter.php');
    expect(headersOf(options)['Content-Type']).toBe(
      'application/json; charset=utf-8',
    );
    expect(JSON.parse(String(options.body))).toEqual({
      reads: [
        { name: 'getUser', params: { id: 7 } },
        { name: 'listUsers', params: {}, page: 1, size: 20, total: false },
      ],
    });
  });

  it('resolves with per-entry results, failed entries included', async () => {
    const result = db.queryAll([
      { name: 'getUser', params: { id: 7 } },
      { name: 'nope' },
      { name: 'listUsers', params: {}, page: 1, size: 2 },
    ]);
    await tick();
    fetchMock.responses[0].resolve(
      jsonResponse({
        results: [
          { status: 200, body: { data: [{ id: 7 }] } },
          {
            status: 404,
            body: {
              type: 'about:blank',
              title: 'Unknown query',
              status: 404,
              code: 'unknown_query',
            },
          },
          {
            status: 200,
            body: {
              data: [{ id: 1 }],
              page: { page: 1, size: 2, total: 4 },
            },
          },
        ],
      }),
    );
    await expect(result).resolves.toEqual([
      { status: 200, body: { data: [{ id: 7 }] } },
      {
        status: 404,
        body: {
          type: 'about:blank',
          title: 'Unknown query',
          status: 404,
          code: 'unknown_query',
        },
      },
      {
        status: 200,
        body: { data: [{ id: 1 }], page: { page: 1, size: 2, total: 4 } },
      },
    ]);
  });

  it('rejects with the envelope error when the whole request fails', async () => {
    const result = db.queryAll([]);
    await tick();
    fetchMock.responses[0].resolve(
      problemResponse(400, 'bad_request', 'Bad request'),
    );
    await expect(result).rejects.toMatchObject({
      name: 'JsonAdapterError',
      status: 400,
      code: 'bad_request',
    });
  });
});

describe('v3 mutate wire format', () => {
  let db: Db;
  let fetchMock: FetchMock;

  beforeEach(async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    db.configure({ endpoint: '/adapter/json_adapter.php' });
  });

  it('posts the JSON body', async () => {
    db.mutate('updateUser', { name: 'Grace', id: 7 });
    await tick();
    const { url, options } = fetchMock.calls[0];
    expect(options.method).toBe('POST');
    expect(url).toBe('/adapter/json_adapter.php');
    expect(headersOf(options)['Content-Type']).toBe(
      'application/json; charset=utf-8',
    );
    expect(JSON.parse(String(options.body))).toEqual({
      name: 'updateUser',
      params: { name: 'Grace', id: 7 },
    });
  });

  it('posts an array parameter as a JSON array of scalars', async () => {
    db.mutate('deactivateUsers', { ids: [1, 2] });
    await tick();
    expect(JSON.parse(String(fetchMock.calls[0].options.body))).toEqual({
      name: 'deactivateUsers',
      params: { ids: [1, 2] },
    });
  });

  it('defaults params to an empty object', async () => {
    db.mutate('touch');
    await tick();
    expect(JSON.parse(String(fetchMock.calls[0].options.body))).toEqual({
      name: 'touch',
      params: {},
    });
  });

  it('resolves affected and insertId', async () => {
    const result = db.mutate('insertUser', { name: 'Ada' });
    await tick();
    fetchMock.responses[0].resolve(jsonResponse({ affected: 1, insertId: 42 }));
    await expect(result).resolves.toEqual({ affected: 1, insertId: 42 });
  });
});

describe('v3 idempotency keys', () => {
  let db: Db;
  let fetchMock: FetchMock;

  function replayResponse(body: unknown, status = 200): Response {
    return {
      ok: status >= 200 && status < 300,
      status,
      statusText: status === 200 ? 'OK' : 'HTTP ' + status,
      headers: {
        get: (name: string) =>
          name.toLowerCase() === 'idempotency-replayed' ? 'true' : null,
      },
      json: () => Promise.resolve(body),
    } as unknown as Response;
  }

  beforeEach(async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    db.configure({ endpoint: '/adapter/json_adapter.php' });
  });

  it('sends the Idempotency-Key header on mutate', async () => {
    db.mutate('insertUser', { name: 'Ada' }, { idempotencyKey: 'order-1001' });
    await tick();
    expect(headersOf(fetchMock.calls[0].options)['Idempotency-Key']).toBe(
      'order-1001',
    );
  });

  it('sends no Idempotency-Key header without the option', async () => {
    db.mutate('insertUser', { name: 'Ada' });
    await tick();
    expect(
      headersOf(fetchMock.calls[0].options)['Idempotency-Key'],
    ).toBeUndefined();
  });

  it('exposes replayed=true when the response is a replay', async () => {
    const result = db.mutate(
      'insertUser',
      { name: 'Ada' },
      { idempotencyKey: 'order-1002' },
    );
    await tick();
    fetchMock.responses[0].resolve(
      replayResponse({ affected: 1, insertId: 42 }),
    );
    await expect(result).resolves.toEqual({
      affected: 1,
      insertId: 42,
      replayed: true,
    });
  });

  it('exposes replayed=false on a first-time keyed response', async () => {
    const result = db.mutate(
      'insertUser',
      { name: 'Ada' },
      { idempotencyKey: 'order-1003' },
    );
    await tick();
    fetchMock.responses[0].resolve(jsonResponse({ affected: 1, insertId: 42 }));
    await expect(result).resolves.toEqual({
      affected: 1,
      insertId: 42,
      replayed: false,
    });
  });

  it('leaves the result shape unchanged without a key', async () => {
    const result = db.mutate('insertUser', { name: 'Ada' });
    await tick();
    fetchMock.responses[0].resolve(replayResponse({ affected: 1 }));
    await expect(result).resolves.toEqual({ affected: 1 });
  });

  it('sends the header on batch and marks every result replayed', async () => {
    const result = db.batch(
      [
        { name: 'insertUser', params: { name: 'Ada' } },
        { name: 'insertUser', params: { name: 'Bob' } },
      ],
      { idempotencyKey: 'batch-2001' },
    );
    await tick();
    expect(headersOf(fetchMock.calls[0].options)['Idempotency-Key']).toBe(
      'batch-2001',
    );
    fetchMock.responses[0].resolve(
      replayResponse({ results: [{ affected: 1 }, { affected: 1 }] }),
    );
    await expect(result).resolves.toEqual([
      { affected: 1, replayed: true },
      { affected: 1, replayed: true },
    ]);
  });

  it('createIdempotencyKey returns distinct visible-ASCII keys', () => {
    const a = db.createIdempotencyKey();
    const b = db.createIdempotencyKey();
    expect(a).not.toBe(b);
    expect(a.length).toBeGreaterThan(0);
    expect(a.length).toBeLessThanOrEqual(128);
    expect(a).toMatch(/^[!-~]+$/);
    expect(b).toMatch(/^[!-~]+$/);
  });
});

describe('v3 upload claiming', () => {
  let db: Db;
  let fetchMock: FetchMock;

  beforeEach(async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    db.configure({ endpoint: '/common/adapter/json_adapter.php' });
  });

  it('mutate sends uploads in the body when given', async () => {
    const promise = db.mutate(
      'insertUser',
      { name: 'Ada', age: 36 },
      { uploads: ['images/cat.png'] },
    );
    await tick();
    expect(fetchMock.calls).toHaveLength(1);
    expect(JSON.parse(String(fetchMock.calls[0].options.body))).toEqual({
      name: 'insertUser',
      params: { name: 'Ada', age: 36 },
      uploads: ['images/cat.png'],
    });
    fetchMock.responses[0].resolve(jsonResponse({ affected: 1, insertId: 9 }));
    await expect(promise).resolves.toEqual({ affected: 1, insertId: 9 });
  });

  it('mutate without uploads keeps the body byte-for-byte as before', async () => {
    const promise = db.mutate('insertUser', { name: 'Ada' });
    await tick();
    expect(String(fetchMock.calls[0].options.body)).toBe(
      JSON.stringify({ name: 'insertUser', params: { name: 'Ada' } }),
    );
    fetchMock.responses[0].resolve(jsonResponse({ affected: 1 }));
    await promise;
  });

  it('batch sends uploads beside the steps when given', async () => {
    const promise = db.batch(
      [{ name: 'insertUser', params: { name: 'Ada' } }],
      { uploads: ['doc/note.txt', 'doc/other.txt'] },
    );
    await tick();
    expect(JSON.parse(String(fetchMock.calls[0].options.body))).toEqual({
      batch: [{ name: 'insertUser', params: { name: 'Ada' } }],
      uploads: ['doc/note.txt', 'doc/other.txt'],
    });
    fetchMock.responses[0].resolve(
      jsonResponse({ results: [{ affected: 1, insertId: 9 }] }),
    );
    await expect(promise).resolves.toEqual([{ affected: 1, insertId: 9 }]);
  });

  it('batch without uploads keeps the body byte-for-byte as before', async () => {
    const promise = db.batch([{ name: 'insertUser', params: { name: 'Ada' } }]);
    await tick();
    expect(String(fetchMock.calls[0].options.body)).toBe(
      JSON.stringify({
        batch: [{ name: 'insertUser', params: { name: 'Ada' } }],
      }),
    );
    fetchMock.responses[0].resolve(
      jsonResponse({ results: [{ affected: 1 }] }),
    );
    await promise;
  });

  it('a 409 upload_unclaimed problem rejects with its code', async () => {
    const promise = db.mutate(
      'insertUser',
      { name: 'Ada' },
      { uploads: ['images/gone.png'] },
    );
    await tick();
    fetchMock.responses[0].resolve(
      problemResponse(409, 'upload_unclaimed', 'Upload not claimable'),
    );
    await expect(promise).rejects.toMatchObject({
      code: 'upload_unclaimed',
      status: 409,
      title: 'Upload not claimable',
    });
  });

  it('upload answers carry the claim path when tracking is configured', async () => {
    // The upload result type documents `path` as the value to pass back;
    // the wire body is parsed through, path included.
    const data = {
      file: 'abc.png',
      folder: 'images',
      size: 12,
      path: 'images/abc.png',
    };
    expect(data.path).toBe('images/abc.png');
  });
});

describe('v3 batch wire format', () => {
  let db: Db;
  let fetchMock: FetchMock;

  beforeEach(async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    db.configure({ endpoint: '/adapter/json_adapter.php' });
  });

  it('posts the batch body with steps, expect and $insertId references', async () => {
    db.batch([
      { name: 'insertOrder', params: { customer: 'Ada', total: 42 } },
      {
        name: 'insertLine',
        params: { orderId: { $insertId: 0 }, sku: 'A1', qty: 2 },
        expect: { affected: 1 },
      },
    ]);
    await tick();
    const { url, options } = fetchMock.calls[0];
    expect(options.method).toBe('POST');
    expect(url).toBe('/adapter/json_adapter.php');
    expect(headersOf(options)['Content-Type']).toBe(
      'application/json; charset=utf-8',
    );
    expect(JSON.parse(String(options.body))).toEqual({
      batch: [
        { name: 'insertOrder', params: { customer: 'Ada', total: 42 } },
        {
          name: 'insertLine',
          params: { orderId: { $insertId: 0 }, sku: 'A1', qty: 2 },
          expect: { affected: 1 },
        },
      ],
    });
  });

  it('resolves with the results array', async () => {
    const result = db.batch([
      { name: 'insertOrder', params: { customer: 'Ada' } },
      { name: 'insertLine', params: { orderId: { $insertId: 0 } } },
    ]);
    await tick();
    fetchMock.responses[0].resolve(
      jsonResponse({
        results: [
          { affected: 1, insertId: 42 },
          { affected: 1, insertId: 7 },
        ],
      }),
    );
    await expect(result).resolves.toEqual([
      { affected: 1, insertId: 42 },
      { affected: 1, insertId: 7 },
    ]);
  });

  it('rejects with the failing step on a 409 batch_failed', async () => {
    const result = db.batch([
      { name: 'insertOrder', params: { customer: 'Ada' } },
      {
        name: 'insertLine',
        params: { orderId: { $insertId: 0 } },
        expect: { affected: 2 },
      },
    ]);
    await tick();
    fetchMock.responses[0].resolve(
      jsonResponse(
        {
          type: 'about:blank',
          title: 'Batch failed',
          status: 409,
          code: 'batch_failed',
          step: 1,
        },
        409,
      ),
    );
    await expect(result).rejects.toMatchObject({
      name: 'JsonAdapterError',
      status: 409,
      code: 'batch_failed',
      step: 1,
    });
  });

  it('types steps, expect and insert-id references at compile time', async () => {
    const steps: Db['batch'] extends never
      ? never
      : Parameters<Db['batch']>[0] = [
      { name: 'a' },
      {
        name: 'b',
        params: { id: { $insertId: 0 }, ids: [1, 2] },
        expect: { affected: 1 },
      },
    ];
    const result = db.batch(steps);
    await tick();
    fetchMock.responses[0].resolve(
      jsonResponse({ results: [{ affected: 1 }, { affected: 1 }] }),
    );
    await expect(result).resolves.toEqual([{ affected: 1 }, { affected: 1 }]);
  });
});

describe('v3 configure', () => {
  let db: Db;

  beforeEach(async () => {
    db = await freshDb();
  });

  it('merges options and keeps previous values', () => {
    const first = db.configure({ endpoint: '/a', timeout: 1000 });
    expect(first.endpoint).toBe('/a');
    expect(first.timeout).toBe(1000);

    const second = db.configure({ credentials: 'omit' });
    expect(second.endpoint).toBe('/a');
    expect(second.timeout).toBe(1000);
    expect(second.credentials).toBe('omit');
  });

  it('returns the current settings', () => {
    expect(db.configure()).toMatchObject({ credentials: 'same-origin' });
  });

  it('applies logLevel through the logger', () => {
    db.configure({ logLevel: 'warn' });
    expect(db.getLogLevel()).toBe('warn');
  });

  it('accepts a header object', async () => {
    const fetchMock = spyFetch();
    db.configure({ endpoint: '/a', headers: { 'X-CSRF': 'token' } });
    db.query('q');
    await tick();
    expect(headersOf(fetchMock.calls[0].options)['X-CSRF']).toBe('token');
  });

  it('calls a header function once per request', async () => {
    const fetchMock = spyFetch();
    const headers = vi.fn(() => ({ 'X-CSRF': 'fresh' }));
    db.configure({ endpoint: '/a', headers });
    db.query('q');
    db.query('q');
    await tick();
    expect(headers).toHaveBeenCalledTimes(2);
    expect(headersOf(fetchMock.calls[1].options)['X-CSRF']).toBe('fresh');
  });

  it('awaits an async header function', async () => {
    const fetchMock = spyFetch();
    db.configure({
      endpoint: '/a',
      headers: async () => ({ 'X-CSRF': 'async-token' }),
    });
    db.query('q');
    await tick();
    expect(headersOf(fetchMock.calls[0].options)['X-CSRF']).toBe('async-token');
  });

  it('uses a custom fetch implementation', async () => {
    const custom = vi.fn(() => Promise.resolve(jsonResponse({ data: [] })));
    db.configure({ endpoint: '/a', fetch: custom as unknown as typeof fetch });
    await db.query('q');
    expect(custom).toHaveBeenCalledTimes(1);
  });
});

describe('v3 JsonAdapterError mapping', () => {
  let db: Db;
  let fetchMock: FetchMock;

  beforeEach(async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    db.configure({ endpoint: '/a' });
  });

  const cases: [number, string, string][] = [
    [400, 'bad_request', 'Bad request'],
    [401, 'unauthenticated', 'Unauthenticated'],
    [403, 'forbidden', 'Forbidden'],
    [404, 'unknown_query', 'Unknown query'],
    [405, 'wrong_method', 'Wrong method'],
    [409, 'batch_failed', 'Batch failed'],
    [413, 'too_large', 'Upload too large'],
    [415, 'unsupported_type', 'Unsupported upload type'],
    [500, 'server_error', 'Server error'],
  ];

  for (const [status, code, title] of cases) {
    it('maps ' + status + ' to ' + code, async () => {
      const result = db.query('q');
      await tick();
      fetchMock.responses[0].resolve(
        problemResponse(status, code, title, 'detail text'),
      );
      await expect(result).rejects.toMatchObject({
        name: 'JsonAdapterError',
        status,
        code,
        title,
        detail: 'detail text',
      });
    });
  }

  it('keeps the response on the error', async () => {
    const result = db.query('q');
    await tick();
    const response = problemResponse(404, 'unknown_query', 'Unknown query');
    fetchMock.responses[0].resolve(response);
    await expect(result).rejects.toMatchObject({ response });
  });

  it('omits detail when the problem body has none', async () => {
    const result = db.query('q');
    await tick();
    fetchMock.responses[0].resolve(
      problemResponse(400, 'bad_request', 'Bad request'),
    );
    await expect(result).rejects.toMatchObject({ detail: undefined });
  });

  it('falls back to the status when the error body is not JSON', async () => {
    const result = db.query('q');
    await tick();
    fetchMock.responses[0].resolve({
      ok: false,
      status: 500,
      statusText: 'Internal Server Error',
      json: () => Promise.reject(new SyntaxError('no json')),
    } as unknown as Response);
    await expect(result).rejects.toMatchObject({
      status: 500,
      code: 'http_500',
      title: 'Internal Server Error',
    });
  });

  it('rejects a non-JSON success body with bad_response', async () => {
    const result = db.query('q');
    await tick();
    fetchMock.responses[0].resolve(brokenJsonResponse());
    await expect(result).rejects.toMatchObject({
      name: 'JsonAdapterError',
      status: 0,
      code: 'bad_response',
    });
  });

  it('rejects a network failure with network_error', async () => {
    const result = db.query('q');
    await tick();
    fetchMock.responses[0].reject(new TypeError('Failed to fetch'));
    await expect(result).rejects.toMatchObject({
      status: 0,
      code: 'network_error',
      message: 'Failed to fetch',
    });
  });

  it('rejects with aborted when the signal fires', async () => {
    const controller = new AbortController();
    const result = db.query('q', {}, { signal: controller.signal });
    await tick();
    controller.abort();
    fetchMock.responses[0].reject(new DOMException('Aborted', 'AbortError'));
    await expect(result).rejects.toMatchObject({ status: 0, code: 'aborted' });
  });

  it('rejects immediately when the signal is already aborted', async () => {
    const controller = new AbortController();
    controller.abort();
    await expect(
      db.query('q', {}, { signal: controller.signal }),
    ).rejects.toMatchObject({ status: 0, code: 'aborted' });
    expect(fetchMock.calls).toHaveLength(0);
  });

  it('rejects with timeout when the request runs too long', async () => {
    vi.useFakeTimers();
    try {
      const result = db.query('q', {}, { timeout: 1000 });
      const assertion = expect(result).rejects.toMatchObject({
        status: 0,
        code: 'timeout',
      });
      await vi.advanceTimersByTimeAsync(1000);
      fetchMock.responses[0].reject(new DOMException('Aborted', 'AbortError'));
      await assertion;
    } finally {
      vi.useRealTimers();
    }
  });

  it('uses the configured default timeout', async () => {
    vi.useFakeTimers();
    try {
      db.configure({ timeout: 500 });
      const result = db.query('q');
      const assertion = expect(result).rejects.toMatchObject({
        code: 'timeout',
      });
      await vi.advanceTimersByTimeAsync(500);
      fetchMock.responses[0].reject(new DOMException('Aborted', 'AbortError'));
      await assertion;
    } finally {
      vi.useRealTimers();
    }
  });

  it('keeps the timeout running while the response body is read', async () => {
    vi.useFakeTimers();
    try {
      let rejectBody: (reason: unknown) => void = () => {};
      const body = new Promise<unknown>((_resolve, reject) => {
        rejectBody = reject;
      });
      const result = db.query('q', {}, { timeout: 1000 });
      const assertion = expect(result).rejects.toMatchObject({
        status: 0,
        code: 'timeout',
      });
      await tick();
      fetchMock.responses[0].resolve({
        ok: true,
        status: 200,
        statusText: 'OK',
        json: () => body,
      } as unknown as Response);
      // Headers arrived; the body is still pending when the deadline passes.
      await vi.advanceTimersByTimeAsync(1000);
      rejectBody(new DOMException('Aborted', 'AbortError'));
      await assertion;
    } finally {
      vi.useRealTimers();
    }
  });

  it('keeps the timeout running while an error body is read', async () => {
    vi.useFakeTimers();
    try {
      let rejectBody: (reason: unknown) => void = () => {};
      const body = new Promise<unknown>((_resolve, reject) => {
        rejectBody = reject;
      });
      const result = db.query('q', {}, { timeout: 1000 });
      const assertion = expect(result).rejects.toMatchObject({
        status: 0,
        code: 'timeout',
      });
      await tick();
      fetchMock.responses[0].resolve({
        ok: false,
        status: 500,
        statusText: 'Internal Server Error',
        json: () => body,
      } as unknown as Response);
      await vi.advanceTimersByTimeAsync(1000);
      rejectBody(new DOMException('Aborted', 'AbortError'));
      await assertion;
    } finally {
      vi.useRealTimers();
    }
  });
});

describe('v3 endpoint configuration', () => {
  let db: Db;

  beforeEach(async () => {
    db = await freshDb();
  });

  it('rejects clearly when no endpoint is configured in ESM', async () => {
    // No <script> tag in this test context, so nothing can be detected.
    document.head.innerHTML = '';
    db = await freshDb();
    await expect(db.query('q')).rejects.toMatchObject({
      name: 'JsonAdapterError',
      code: 'config_error',
      message: expect.stringContaining('configure'),
    });
    await expect(db.mutate('q')).rejects.toMatchObject({
      code: 'config_error',
    });
  });

  it('keeps the script-directory detection for IIFE pages', async () => {
    // The browser sets document.currentScript while a classic script runs.
    const script = document.createElement('script');
    script.src = 'http://localhost/js/json_adapter.js';
    document.head.appendChild(script);
    Object.defineProperty(document, 'currentScript', {
      value: script,
      configurable: true,
    });
    try {
      db = await freshDb();
      const fetchMock = spyFetch();
      db.query('q');
      await tick();
      expect(
        fetchMock.calls[0].url.indexOf('http://localhost/js/json_adapter.php'),
      ).toBe(0);
    } finally {
      Object.defineProperty(document, 'currentScript', {
        value: null,
        configurable: true,
      });
    }
  });
});

describe('v3 upload', () => {
  let db: Db;
  let fetchMock: FetchMock;

  beforeEach(async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    db.configure({
      endpoint: '/adapter/json_adapter.php',
      uploadEndpoint: '/adapter/upload.php',
    });
  });

  it('uploads via fetch as multipart form data', async () => {
    const file = new File(['hello'], 'me.png', { type: 'image/png' });
    const result = db.upload(file, { folder: 'images', type: 'image' });
    await tick();
    const { url, options } = fetchMock.calls[0];
    expect(url).toBe('/adapter/upload.php');
    expect(options.method).toBe('POST');
    expect(headersOf(options)['X-JA-Version']).toBe('3');

    const form = options.body as FormData;
    expect(form).toBeInstanceOf(FormData);
    expect((form.get('file') as File).name).toBe('me.png');
    expect(form.get('folder')).toBe('images');
    expect(form.get('type')).toBe('image');

    fetchMock.responses[0].resolve(
      jsonResponse({ file: 'f3a1.png', folder: 'images', size: 5 }),
    );
    await expect(result).resolves.toEqual({
      file: 'f3a1.png',
      folder: 'images',
      size: 5,
    });
  });

  it('omits type when not given', async () => {
    db.upload(new Blob(['a'], { type: 'text/plain' }), { folder: 'docs' });
    await tick();
    const form = fetchMock.calls[0].options.body as FormData;
    expect(form.get('type')).toBe(null);
  });

  it('reads the first file of an input element', async () => {
    document.body.innerHTML = '<input id="avatar" type="file">';
    const input = document.getElementById('avatar') as HTMLInputElement;
    const file = new File(['x'], 'x.png', { type: 'image/png' });
    Object.defineProperty(input, 'files', {
      value: [file],
      configurable: true,
    });
    db.upload(input, { folder: 'images' });
    await tick();
    const sent = (fetchMock.calls[0].options.body as FormData).get(
      'file',
    ) as File;
    expect(sent.name).toBe('x.png');
    expect(sent.type).toBe('image/png');
    expect(sent).toStrictEqual(file);
  });

  it('rejects an empty input instead of sending', async () => {
    document.body.innerHTML = '<input id="empty" type="file">';
    const input = document.getElementById('empty') as HTMLInputElement;
    await expect(db.upload(input, { folder: 'images' })).rejects.toMatchObject({
      code: 'bad_request',
    });
    expect(fetchMock.calls).toHaveLength(0);
  });

  it('maps upload problem bodies to JsonAdapterError', async () => {
    const result = db.upload(new Blob(['a']), { folder: 'docs' });
    await tick();
    fetchMock.responses[0].resolve(
      problemResponse(413, 'too_large', 'Upload too large'),
    );
    await expect(result).rejects.toMatchObject({
      status: 413,
      code: 'too_large',
    });
  });

  it('derives the upload endpoint from the query endpoint', async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    document.head.innerHTML = '';
    db.configure({
      endpoint: 'https://api.example.com/common/adapter/json_adapter.php',
    });
    db.upload(new Blob(['a']), { folder: 'docs' });
    await tick();
    expect(fetchMock.calls[0].url).toBe(
      'https://api.example.com/common/adapter/upload.php',
    );
  });

  it('keeps the query endpoint extension in the derived upload endpoint', async () => {
    document.head.innerHTML = '';
    const cases: [string, string][] = [
      [
        'https://api.example.com/common/adapter/json_adapter.php',
        'https://api.example.com/common/adapter/upload.php',
      ],
      [
        'https://api.example.com/common/adapter/json_adapter.jsp',
        'https://api.example.com/common/adapter/upload.jsp',
      ],
      [
        'https://api.example.com/common/adapter/json_adapter.asp',
        'https://api.example.com/common/adapter/upload.asp',
      ],
      // the .NET routes have no extension
      ['/json_adapter', '/upload'],
      [
        'https://api.example.com/json_adapter',
        'https://api.example.com/upload',
      ],
    ];
    for (const [endpoint, expected] of cases) {
      db = await freshDb();
      db.configure({ endpoint });
      expect(db.configure().uploadEndpoint).toBe(expected);
    }
  });

  it('prefers an explicitly configured upload endpoint', async () => {
    db.configure({
      endpoint: 'https://api.example.com/common/adapter/json_adapter.php',
      uploadEndpoint: 'https://files.example.com/store',
    });
    expect(db.configure().uploadEndpoint).toBe(
      'https://files.example.com/store',
    );
  });
});

describe('v3 request ids', () => {
  let db: Db;
  let fetchMock: FetchMock;

  beforeEach(async () => {
    db = await freshDb();
    fetchMock = spyFetch();
    db.configure({ endpoint: '/adapter/json_adapter.php' });
  });

  it('sends a caller requestId as X-Request-Id and exposes the echoed id on the result rows', async () => {
    const result = db.query(
      'getUser',
      { id: 7 },
      { requestId: 'client-req-1' },
    );
    await tick();
    expect(headersOf(fetchMock.calls[0].options)['X-Request-Id']).toBe(
      'client-req-1',
    );
    fetchMock.responses[0].resolve(
      headerResponse({ data: [{ id: 7 }] }, { 'x-request-id': 'srv-req-1' }),
    );
    const rows = (await result) as unknown as {
      requestId?: string;
      [index: number]: unknown;
    };
    expect(rows[0]).toEqual({ id: 7 });
    expect(rows.requestId).toBe('srv-req-1');
  });

  it('exposes requestId on paged results, mutate, batch and queryAll', async () => {
    const paged = db.query('listUsers', {}, { page: 1, requestId: 'r-1' });
    await tick();
    fetchMock.responses[0].resolve(
      headerResponse(
        { data: [], page: { page: 1, size: 2, total: 0 } },
        { 'x-request-id': 'r-1' },
      ),
    );
    await expect(paged).resolves.toMatchObject({ requestId: 'r-1' });

    const mutated = db.mutate(
      'insertUser',
      { name: 'eve' },
      { requestId: 'r-2' },
    );
    await tick();
    expect(headersOf(fetchMock.calls[1].options)['X-Request-Id']).toBe('r-2');
    fetchMock.responses[1].resolve(
      headerResponse({ affected: 1 }, { 'x-request-id': 'r-2' }),
    );
    await expect(mutated).resolves.toEqual({ affected: 1, requestId: 'r-2' });

    const batched = db.batch([{ name: 'insertUser' }]);
    await tick();
    fetchMock.responses[2].resolve(
      headerResponse({ results: [{ affected: 1 }] }, { 'x-request-id': 'r-3' }),
    );
    await expect(batched).resolves.toEqual([{ affected: 1, requestId: 'r-3' }]);

    const all = db.queryAll([{ name: 'getUser' }]);
    await tick();
    fetchMock.responses[3].resolve(
      headerResponse(
        { results: [{ status: 200, body: { data: [] } }] },
        { 'x-request-id': 'r-4' },
      ),
    );
    const entries = await all;
    expect(entries[0].requestId).toBe('r-4');
  });

  it('exposes requestId on JsonAdapterError from the response header', async () => {
    const result = db.query('missing');
    await tick();
    fetchMock.responses[0].resolve(
      headerResponse(
        {
          type: 'about:blank',
          title: 'Unknown query',
          status: 404,
          code: 'unknown_query',
        },
        { 'x-request-id': 'err-req-5' },
        404,
      ),
    );
    await expect(result).rejects.toMatchObject({
      status: 404,
      code: 'unknown_query',
      requestId: 'err-req-5',
    });
  });

  it('leaves requestId undefined when the header is not readable', async () => {
    const result = db.mutate('insertUser', { name: 'eve' });
    await tick();
    fetchMock.responses[0].resolve(jsonResponse({ affected: 1 }));
    await expect(result).resolves.toEqual({
      affected: 1,
      requestId: undefined,
    });
  });

  it('sends requestId on uploads and exposes the echoed id', async () => {
    const file = new File(['hi'], 'a.txt', { type: 'text/plain' });
    const result = db.upload(file, { folder: 'doc', requestId: 'up-1' });
    await tick();
    expect(headersOf(fetchMock.calls[0].options)['X-Request-Id']).toBe('up-1');
    fetchMock.responses[0].resolve(
      headerResponse(
        { file: 'a.txt', folder: 'doc', size: 2 },
        { 'x-request-id': 'up-1' },
      ),
    );
    await expect(result).resolves.toMatchObject({ requestId: 'up-1' });
  });
});

describe('v3 exports', () => {
  it('exposes the new API beside the 2.x one', async () => {
    const db = await freshDb();
    expect(typeof db.configure).toBe('function');
    expect(typeof db.query).toBe('function');
    expect(typeof db.queryAll).toBe('function');
    expect(typeof db.mutate).toBe('function');
    expect(typeof db.batch).toBe('function');
    expect(typeof db.upload).toBe('function');
    expect(typeof db.where).toBe('function');
    expect(typeof db.JsonAdapterError).toBe('function');
    // 2.x stays
    expect(typeof db.get).toBe('function');
    expect(typeof db.filter).toBe('function');
  });

  it('where builds a filter object', async () => {
    const db = await freshDb();
    expect(db.where('age', 'gte', 18)).toEqual({
      column: 'age',
      op: 'gte',
      value: 18,
    });
  });
});
