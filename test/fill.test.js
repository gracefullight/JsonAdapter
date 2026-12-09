import { beforeEach, describe, expect, it, vi } from 'vitest';
import { freshDb } from './helpers.js';

let db;

beforeEach(() => {
  db = freshDb();
  document.body.innerHTML = [
    '<input name="title" type="text">',
    '<input name="active" type="radio" value="1">',
    '<input name="active" type="radio" value="0">',
    '<input name="tags" type="checkbox" value="js">',
    '<input name="tags" type="checkbox" value="css">',
    '<select name="city"><option value=""></option><option value="seoul"></option><option value="busan"></option></select>',
    '<textarea name="bio"></textarea>',
    '<div name="summary"></div>',
  ].join('');
});

const byName = (name) => document.querySelector('[name="' + name + '"]');
const checkedValues = (name) =>
  Array.from(document.querySelectorAll('[name="' + name + '"]'))
    .filter((el) => el.checked)
    .map((el) => el.value);

describe('db.fill', () => {
  it('sets text inputs, selects and textareas by name', () => {
    db.fill({ title: 'hello', city: 'busan', bio: 'line' });
    expect(byName('title').value).toBe('hello');
    expect(byName('city').value).toBe('busan');
    expect(byName('bio').value).toBe('line');
  });

  it('checks the matching radio and checkbox', () => {
    db.fill({ active: '0', tags: 'css' });
    expect(checkedValues('active')).toEqual(['0']);
    expect(checkedValues('tags')).toEqual(['css']);
  });

  it('leaves unmatched radio and checkbox values unchecked', () => {
    db.fill({ active: '9', tags: 'nope' });
    expect(checkedValues('active')).toEqual([]);
    expect(checkedValues('tags')).toEqual([]);
  });

  it('writes raw html into other elements (current behavior)', () => {
    db.fill({ summary: '<b>bold</b>' });
    expect(byName('summary').innerHTML).toBe('<b>bold</b>');
  });

  it('maps textarea values through a callback', () => {
    const hook = vi.fn((value) => 'x' + value);
    db.fill({ bio: 'hi' }, { bio: hook });
    expect(hook).toHaveBeenCalledWith('hi');
    expect(byName('bio').value).toBe('xhi');
  });

  it('keeps textarea content when a callback is used in post-process mode', () => {
    const hook = vi.fn((value) => 'x' + value);
    db.fill({ bio: 'hi' }, { bio: hook }, true);
    expect(hook).toHaveBeenCalledWith('hi');
    expect(byName('bio').value).toBe('');
  });

  it('maps other elements through a callback as html', () => {
    const hook = vi.fn((value) => '<i>' + value + '</i>');
    db.fill({ summary: 'hey' }, { summary: hook });
    expect(hook).toHaveBeenCalledWith('hey');
    expect(byName('summary').innerHTML).toBe('<i>hey</i>');
  });

  it('leaves unknown names untouched', () => {
    expect(() => db.fill({ missing: 'x' })).not.toThrow();
  });

  it('accepts an empty data object', () => {
    expect(() => db.fill()).not.toThrow();
    expect(() => db.fill({})).not.toThrow();
  });
});
