import { beforeEach, describe, expect, it } from 'vitest';
import { freshDb, spyAjax } from './helpers.js';

let db;
let ajax;

beforeEach(() => {
  db = freshDb();
  ajax = spyAjax();
});

describe('db.filter', () => {
  it('returns false when column or sign is missing', () => {
    expect(db.filter('', 'eq', 1)).toBe(false);
    expect(db.filter(null, 'eq', 1)).toBe(false);
    expect(db.filter('age', '', 1)).toBe(false);
    expect(db.filter('age', undefined, 1)).toBe(false);
  });

  it('requires an array value for range signs', () => {
    expect(db.filter('age', 'in', 1)).toBe(false);
    expect(db.filter('age', 'i', 'x')).toBe(false);
    expect(db.filter('age', 'notin', 'x')).toBe(false);
    expect(db.filter('age', 'ni', 'x')).toBe(false);
    expect(db.filter('age', 'btw', 'x')).toBe(false);
    expect(db.filter('age', 'between', 'x')).toBe(false);
    expect(db.filter('age', 'BETWEEN', 'x')).toBe(false);
  });

  it('queues a filter with value and format', () => {
    db.filter('created_at', 'lt', 123, 'DATE');
    db.get({ host: 'h', name: 'n', param: [] });
    expect(ajax.calls[0].data.ja_filter).toEqual([
      { column: 'created_at', sign: 'lt', value: 123, format: 'DATE' },
    ]);
  });

  it('defaults value and format to empty strings', () => {
    db.filter('code', 'notnull');
    db.get({ host: 'h', name: 'n', param: [] });
    expect(ajax.calls[0].data.ja_filter).toEqual([
      { column: 'code', sign: 'notnull', value: '', format: '' },
    ]);
  });

  it('coerces falsy values to an empty string (current behavior)', () => {
    db.filter('flag', 'eq', 0);
    db.get({ host: 'h', name: 'n', param: [] });
    expect(ajax.calls[0].data.ja_filter[0].value).toBe('');
  });

  it('accumulates nested filters until the next request consumes them', () => {
    db.filter('age', 'gt', 10);
    db.filter('name', 'like', 'kim');
    db.filter('role', 'in', ['a', 'b']);
    db.get({ host: 'h', name: 'n', param: [] });
    expect(ajax.calls[0].data.ja_filter).toEqual([
      { column: 'age', sign: 'gt', value: 10, format: '' },
      { column: 'name', sign: 'like', value: 'kim', format: '' },
      { column: 'role', sign: 'in', value: ['a', 'b'], format: '' },
    ]);
  });
});
