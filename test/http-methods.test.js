import { beforeEach, describe, expect, it } from 'vitest';
import { freshDb, spyAjax } from './helpers.js';

let db;
let ajax;

beforeEach(() => {
  db = freshDb();
  ajax = spyAjax();
});

describe('db.get', () => {
  it('sends getDBFunc params to the default adapter path', () => {
    db.get({ host: 'mydb', name: 'getUser', param: [1, 2], paging: true, decode: true });

    expect(ajax.calls).toHaveLength(1);
    const settings = ajax.calls[0];
    expect(settings.method).toBe('get');
    expect(settings.url).toBe('http://localhost/js/json_adapter.php');
    expect(settings.dataType).toBe('json');
    expect(settings.contentType).toBe('application/json; charset=UTF-8');
    expect(settings.data).toEqual({
      ja_host: 'mydb',
      ja_type: 'getDBFunc',
      ja_name: 'getUser',
      ja_param: [1, 2],
      ja_paging: true,
      ja_decode: true,
      ja_filter: undefined,
    });
  });

  it('omits ja_decode when decode is not a boolean', () => {
    db.get({ host: 'h', name: 'n', param: [], decode: 'yes' });
    expect(ajax.calls[0].data.ja_decode).toBeUndefined();
  });

  it('omits ja_paging when paging is not set', () => {
    db.get({ host: 'h', name: 'n', param: [] });
    expect(ajax.calls[0].data.ja_paging).toBeUndefined();
  });

  it('passes the raw payload when a custom url is given', () => {
    const p = { any: 'thing' };
    db.get(p, 'http://example.com/custom');
    expect(ajax.calls[0].url).toBe('http://example.com/custom');
    expect(ajax.calls[0].data).toBe(p);
  });

  it('attaches call metadata headers', () => {
    db.get({ host: 'h', name: 'n', param: [] });
    const headers = ajax.calls[0].headers;
    expect(headers['x-ja-callfrom']).toBe(window.location.href);
    expect(headers['cache-control']).toBe('no-cache');
    expect(Number.isInteger(headers['x-ja-calltime'])).toBe(true);
  });

  it('consumes and clears queued filters', () => {
    db.filter('age', 'gt', 10);
    db.get({ host: 'h', name: 'n', param: [] });
    expect(ajax.calls[0].data.ja_filter).toEqual([
      { column: 'age', sign: 'gt', value: 10, format: '' },
    ]);
    db.get({ host: 'h', name: 'n', param: [] });
    expect(ajax.calls[1].data.ja_filter).toBeUndefined();
  });

  it('returns a thenable that resolves with the server response', async () => {
    const request = db.get({ host: 'h', name: 'n', param: [] });
    const result = new Promise((resolve) => {
      request.then((response) => resolve(response));
    });
    ajax.deferreds[0].resolve({ code: 1 }, 'success', {});
    await expect(result).resolves.toEqual({ code: 1 });
  });
});

describe('db.post', () => {
  it('sends setDBFunc as a JSON body', () => {
    db.post({ host: 'h', name: 'insertUser', param: [{ a: 1 }] });
    const settings = ajax.calls[0];
    expect(settings.method).toBe('post');
    expect(settings.url).toBe('http://localhost/js/json_adapter.php');
    expect(settings.contentType).toBe('application/json; charset=UTF-8');
    expect(JSON.parse(settings.data)).toEqual({
      ja_host: 'h',
      ja_type: 'setDBFunc',
      ja_name: 'insertUser',
      ja_param: [{ a: 1 }],
    });
  });

  it('ignores paging and decode', () => {
    db.post({ host: 'h', name: 'n', param: [], paging: true, decode: true });
    const body = JSON.parse(ajax.calls[0].data);
    expect(body.ja_paging).toBeUndefined();
    expect(body.ja_decode).toBeUndefined();
  });

  it('does not attach queued filters and keeps the queue for later requests', () => {
    db.filter('id', 'eq', 3);
    db.post({ host: 'h', name: 'n', param: [] });
    expect(JSON.parse(ajax.calls[0].data).ja_filter).toBeUndefined();
    db.get({ host: 'h', name: 'n', param: [] });
    expect(ajax.calls[1].data.ja_filter).toEqual([
      { column: 'id', sign: 'eq', value: 3, format: '' },
    ]);
  });

  it('json-stringifies the raw payload when a custom url is given', () => {
    const p = { any: 'thing' };
    db.post(p, 'http://example.com/custom');
    expect(ajax.calls[0].url).toBe('http://example.com/custom');
    expect(ajax.calls[0].data).toBe(JSON.stringify(p));
  });
});

describe('db.put', () => {
  it('sends setDBFunc with queued filters as a JSON body', () => {
    db.filter('code', 'in', [1, 2]);
    db.put({ host: 'h', name: 'n', param: [] });
    const settings = ajax.calls[0];
    expect(settings.method).toBe('put');
    expect(JSON.parse(settings.data)).toEqual({
      ja_host: 'h',
      ja_type: 'setDBFunc',
      ja_name: 'n',
      ja_param: [],
      ja_filter: [{ column: 'code', sign: 'in', value: [1, 2], format: '' }],
    });
  });

  it('json-stringifies the raw payload when a custom url is given', () => {
    const p = { any: 'thing' };
    db.put(p, 'http://example.com/custom');
    expect(ajax.calls[0].url).toBe('http://example.com/custom');
    expect(ajax.calls[0].data).toBe(JSON.stringify(p));
  });
});

describe('db.delete', () => {
  it('sends setDBFunc with queued filters as a JSON body', () => {
    db.filter('code', 'eq', 7);
    db.delete({ host: 'h', name: 'n', param: [] });
    const settings = ajax.calls[0];
    expect(settings.method).toBe('delete');
    expect(JSON.parse(settings.data)).toEqual({
      ja_host: 'h',
      ja_type: 'setDBFunc',
      ja_name: 'n',
      ja_param: [],
      ja_filter: [{ column: 'code', sign: 'eq', value: 7, format: '' }],
    });
  });

  it('json-stringifies the raw payload when a custom url is given', () => {
    const p = { any: 'thing' };
    db.delete(p, 'http://example.com/custom');
    expect(ajax.calls[0].url).toBe('http://example.com/custom');
    expect(ajax.calls[0].data).toBe(JSON.stringify(p));
  });
});
