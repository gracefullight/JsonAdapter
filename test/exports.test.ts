import { describe, expect, it } from 'vitest';
import * as db from '../src/index.ts';

describe('public exports', () => {
  it('exposes the expected public API', () => {
    expect(typeof db.get).toBe('function');
    expect(typeof db.post).toBe('function');
    expect(typeof db.put).toBe('function');
    expect(typeof db.delete).toBe('function');
    expect(typeof db.filter).toBe('function');
    expect(typeof db.debug).toBe('function');
    expect(typeof db.log).toBe('function');
    expect(typeof db.fill).toBe('function');

    expect(typeof db.promise).toBe('object');
    expect(typeof db.promise.start).toBe('function');
    expect(typeof db.promise.end).toBe('function');
    expect(typeof db.promise.result).toBe('function');
    expect(typeof db.promise.set).toBe('function');

    expect(typeof db.file).toBe('object');
    expect(typeof db.file.upload).toBe('function');
    expect(typeof db.file.delete).toBe('function');

    expect(typeof db.batch).toBe('function');

    expect(typeof db.format).toBe('object');
    expect(typeof db.format.innerJoin).toBe('function');
  });
});
