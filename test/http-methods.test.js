import { beforeEach, describe, expect, it } from 'vitest';
import {
  brokenJsonResponse,
  freshDb,
  jsonResponse,
  queryOf,
  spyFetch,
} from './helpers.js';

let db;
let fetchMock;

beforeEach(async () => {
  db = await freshDb();
  fetchMock = spyFetch();
});

describe('db.get', () => {
  it('sends getDBFunc params as a query string to the default adapter path', async () => {
    db.get({
      host: 'mydb',
      name: 'getUser',
      param: [1, 2],
      paging: true,
      decode: true,
    });

    expect(fetchMock.calls).toHaveLength(1);
    const { url, options } = fetchMock.calls[0];
    expect(options.method).toBe('get');
    expect(url.indexOf('http://localhost/js/json_adapter.php?')).toBe(0);

    const query = queryOf(url);
    expect(query.get('ja_host')).toBe('mydb');
    expect(query.get('ja_type')).toBe('getDBFunc');
    expect(query.get('ja_name')).toBe('getUser');
    expect(query.getAll('ja_param[]')).toEqual(['1', '2']);
    expect(query.get('ja_paging')).toBe('true');
    expect(query.get('ja_decode')).toBe('true');
    expect(query.get('ja_filter')).toBe(null);
  });

  it('omits ja_decode and ja_paging when unset', async () => {
    db.get({ host: 'h', name: 'n', param: [], decode: 'yes' });
    const query = queryOf(fetchMock.calls[0].url);
    expect(query.get('ja_decode')).toBe(null);
    expect(query.get('ja_paging')).toBe(null);
  });

  it('sends custom typed queries as getDBCust', async () => {
    db.get({ host: 'h', type: 'custom', name: 'n', param: [] });
    expect(queryOf(fetchMock.calls[0].url).get('ja_type')).toBe('getDBCust');
  });

  it('serializes the raw payload when a custom url is given', async () => {
    const p = { any: 'thing', deep: { key: 'v' }, list: [1] };
    db.get(p, 'http://example.com/custom');
    expect(fetchMock.calls[0].url).toBe(
      'http://example.com/custom?any=thing&deep%5Bkey%5D=v&list%5B%5D=1',
    );
  });

  it('appends with & when the custom url already has a query', async () => {
    db.get({ a: 1 }, 'http://example.com/custom?keep=1');
    expect(fetchMock.calls[0].url).toBe('http://example.com/custom?keep=1&a=1');
  });

  it('attaches call metadata headers, including X-JA-Version: 2', async () => {
    db.get({ host: 'h', name: 'n', param: [] });
    const headers = fetchMock.calls[0].options.headers;
    expect(headers['content-type']).toBe('application/json; charset=UTF-8');
    expect(headers['X-JA-Version']).toBe('2');
    expect(headers['x-ja-callfrom']).toBe(window.location.href);
    expect(headers['cache-control']).toBe('no-cache');
    expect(Number.isInteger(Number(headers['x-ja-calltime']))).toBe(true);
  });

  it('sends X-JA-Version: 2 on every 2.x write method', async () => {
    db.post({ host: 'h', name: 'n', param: [] });
    db.put({ host: 'h', name: 'n', param: [] });
    db.delete({ host: 'h', name: 'n', param: [] });
    for (const call of fetchMock.calls) {
      expect(call.options.headers['X-JA-Version']).toBe('2');
    }
  });

  it('consumes and clears queued filters', async () => {
    db.filter('age', 'gt', 10);
    db.get({ host: 'h', name: 'n', param: [] });

    const query = queryOf(fetchMock.calls[0].url);
    expect(query.get('ja_filter[0][column]')).toBe('age');
    expect(query.get('ja_filter[0][sign]')).toBe('gt');
    expect(query.get('ja_filter[0][value]')).toBe('10');
    expect(query.get('ja_filter[0][format]')).toBe('');

    db.get({ host: 'h', name: 'n', param: [] });
    expect(queryOf(fetchMock.calls[1].url).get('ja_filter[0][column]')).toBe(
      null,
    );
  });

  it('returns a thenable resolving with (data, status, response)', async () => {
    const request = db.get({ host: 'h', name: 'n', param: [] });
    const result = new Promise((resolve) => {
      request.then((data, status, response) =>
        resolve({ data, status, ok: response.ok }),
      );
    });
    fetchMock.responses[0].resolve(jsonResponse({ code: 1 }));
    await expect(result).resolves.toEqual({
      data: { code: 1 },
      status: 'success',
      ok: true,
    });
  });

  it('fails with (response, status, cause) on http errors', async () => {
    const request = db.get({ host: 'h', name: 'n', param: [] });
    const result = new Promise((resolve) => {
      request.fail((response, status, cause) =>
        resolve({ status, ok: response && response.ok, cause }),
      );
    });
    fetchMock.responses[0].resolve(jsonResponse({ message: 'boom' }, 500));
    const failure = await result;
    expect(failure.status).toBe('error');
    expect(failure.ok).toBe(false);
    expect(failure.cause).toBe(null);
  });

  it('fails with parsererror on invalid json bodies', async () => {
    const request = db.get({ host: 'h', name: 'n', param: [] });
    const result = new Promise((resolve) => {
      request.fail((response, status) => resolve({ status, ok: response.ok }));
    });
    fetchMock.responses[0].resolve(brokenJsonResponse());
    await expect(result).resolves.toEqual({ status: 'parsererror', ok: true });
  });

  it('fails with a network error cause when fetch rejects', async () => {
    const request = db.get({ host: 'h', name: 'n', param: [] });
    const result = new Promise((resolve) => {
      request.fail((response, status, cause) =>
        resolve({ status, response, message: cause && cause.message }),
      );
    });
    fetchMock.responses[0].reject(new TypeError('Failed to fetch'));
    await expect(result).resolves.toEqual({
      status: 'error',
      response: null,
      message: 'Failed to fetch',
    });
  });
});

describe('db.post', () => {
  it('sends setDBFunc as a JSON body', async () => {
    db.post({ host: 'h', name: 'insertUser', param: [{ a: 1 }] });
    const { url, options } = fetchMock.calls[0];
    expect(options.method).toBe('post');
    expect(url).toBe('http://localhost/js/json_adapter.php');
    expect(options.headers['content-type']).toBe(
      'application/json; charset=UTF-8',
    );
    expect(JSON.parse(options.body)).toEqual({
      ja_host: 'h',
      ja_type: 'setDBFunc',
      ja_name: 'insertUser',
      ja_param: [{ a: 1 }],
    });
  });

  it('ignores paging and decode', async () => {
    db.post({ host: 'h', name: 'n', param: [], paging: true, decode: true });
    const body = JSON.parse(fetchMock.calls[0].options.body);
    expect(body.ja_paging).toBeUndefined();
    expect(body.ja_decode).toBeUndefined();
  });

  it('does not attach queued filters and keeps the queue for later requests', async () => {
    db.filter('id', 'eq', 3);
    db.post({ host: 'h', name: 'n', param: [] });
    expect(
      JSON.parse(fetchMock.calls[0].options.body).ja_filter,
    ).toBeUndefined();

    db.get({ host: 'h', name: 'n', param: [] });
    expect(queryOf(fetchMock.calls[1].url).get('ja_filter[0][value]')).toBe(
      '3',
    );
  });

  it('json-stringifies the raw payload when a custom url is given', async () => {
    const p = { any: 'thing' };
    db.post(p, 'http://example.com/custom');
    expect(fetchMock.calls[0].url).toBe('http://example.com/custom');
    expect(fetchMock.calls[0].options.body).toBe(JSON.stringify(p));
  });
});

describe('db.put', () => {
  it('sends setDBFunc with queued filters as a JSON body', async () => {
    db.filter('code', 'in', [1, 2]);
    db.put({ host: 'h', name: 'n', param: [] });
    const { options } = fetchMock.calls[0];
    expect(options.method).toBe('put');
    expect(JSON.parse(options.body)).toEqual({
      ja_host: 'h',
      ja_type: 'setDBFunc',
      ja_name: 'n',
      ja_param: [],
      ja_filter: [{ column: 'code', sign: 'in', value: [1, 2], format: '' }],
    });
  });

  it('json-stringifies the raw payload when a custom url is given', async () => {
    const p = { any: 'thing' };
    db.put(p, 'http://example.com/custom');
    expect(fetchMock.calls[0].url).toBe('http://example.com/custom');
    expect(fetchMock.calls[0].options.body).toBe(JSON.stringify(p));
  });
});

describe('db.delete', () => {
  it('sends setDBFunc with queued filters as a JSON body', async () => {
    db.filter('code', 'eq', 7);
    db.delete({ host: 'h', name: 'n', param: [] });
    const { options } = fetchMock.calls[0];
    expect(options.method).toBe('delete');
    expect(JSON.parse(options.body)).toEqual({
      ja_host: 'h',
      ja_type: 'setDBFunc',
      ja_name: 'n',
      ja_param: [],
      ja_filter: [{ column: 'code', sign: 'eq', value: 7, format: '' }],
    });
  });

  it('json-stringifies the raw payload when a custom url is given', async () => {
    const p = { any: 'thing' };
    db.delete(p, 'http://example.com/custom');
    expect(fetchMock.calls[0].url).toBe('http://example.com/custom');
    expect(fetchMock.calls[0].options.body).toBe(JSON.stringify(p));
  });
});

describe('legacy environment compatibility', () => {
  it('works while jQuery is present on the page', async () => {
    window.$ = { fn: { jquery: '3.7.1' } };
    window.jQuery = window.$;
    try {
      db.get({ host: 'h', name: 'n', param: [] });
      expect(fetchMock.calls).toHaveLength(1);
      fetchMock.responses[0].resolve(jsonResponse({ code: 1 }));
      const request = db.get({ host: 'h', name: 'n2', param: [] });
      fetchMock.responses[1].resolve(jsonResponse({ code: 2 }));
      await expect(
        new Promise((resolve) => request.done((data) => resolve(data))),
      ).resolves.toEqual({
        code: 2,
      });
    } finally {
      delete window.$;
      delete window.jQuery;
    }
  });

  it('falls back to the default adapter path without any script tags', async () => {
    document.head.innerHTML = '';
    db = await freshDb();
    db.get({ host: 'h', name: 'n', param: [] });
    expect(
      fetchMock.calls[0].url.indexOf('/common/adapter/json_adapter.php?'),
    ).toBe(0);
  });
});
