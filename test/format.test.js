import { beforeEach, describe, expect, it } from 'vitest';
import { freshDb } from './helpers.js';

let db;

beforeEach(() => {
  db = freshDb();
});

describe('db.format.innerJoin', () => {
  const left = [
    { id: 1, name: 'a' },
    { id: 2, name: 'b' },
  ];
  const right = [
    { id: 1, age: 30 },
    { id: 3, age: 40 },
  ];

  it('merges rows sharing the join key, keeping first-seen order', () => {
    const out = Array.from(db.format.innerJoin(left, right, 'id'));
    expect(out).toEqual([
      { id: 1, name: 'a', age: 30 },
      { id: 2, name: 'b' },
      { id: 3, age: 40 },
    ]);
  });

  it('lets right-side fields overwrite left-side fields on collision', () => {
    const out = Array.from(
      db.format.innerJoin([{ id: 1, v: 'L' }], [{ id: 1, v: 'R' }], 'id'),
    );
    expect(out).toEqual([{ id: 1, v: 'R' }]);
  });

  it('keeps only the selected columns', () => {
    const out = Array.from(db.format.innerJoin(left, right, 'id', ['id', 'age']));
    expect(out).toEqual([{ id: 1, age: 30 }, { id: 2 }, { id: 3, age: 40 }]);
  });

  it('excludes the selected columns when omit is set', () => {
    const out = Array.from(db.format.innerJoin(left, right, 'id', ['name'], 1));
    expect(out).toEqual([
      { id: 1, age: 30 },
      { id: 2 },
      { id: 3, age: 40 },
    ]);
  });

  it('merges rows without the join key into a single row (current behavior)', () => {
    const out = Array.from(db.format.innerJoin([{ name: 'x' }, { name: 'y' }], [{ name: 'z' }], 'id'));
    expect(out).toEqual([{ name: 'z' }]);
  });

  it('returns an empty array for empty input', () => {
    expect(Array.from(db.format.innerJoin([], [], 'id'))).toEqual([]);
  });
});
