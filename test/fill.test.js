import { beforeEach, describe, expect, it, vi } from 'vitest';
import { freshDb } from './helpers.js';

let db;

beforeEach(async () => {
  db = await freshDb();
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

  it('sets every element sharing a name', () => {
    document.body.innerHTML =
      '<input name="duo" type="text"><input name="duo" type="text">';
    db.fill({ duo: 'same' });
    const duo = document.querySelectorAll('[name="duo"]');
    expect(duo[0].value).toBe('same');
    expect(duo[1].value).toBe('same');
  });

  it('checks the matching radio and checkbox', () => {
    db.fill({ active: '0', tags: 'css' });
    expect(checkedValues('active')).toEqual(['0']);
    expect(checkedValues('tags')).toEqual(['css']);
  });

  it('matches radio values by attribute, including numeric zero', () => {
    document.body.innerHTML = '<input name="level" type="radio" value="0">';
    db.fill({ level: 0 });
    expect(document.querySelector('[name="level"]').checked).toBe(true);
  });

  it('leaves unmatched radio and checkbox values unchecked', () => {
    db.fill({ active: '9', tags: 'nope' });
    expect(checkedValues('active')).toEqual([]);
    expect(checkedValues('tags')).toEqual([]);
  });

  it('writes text (not html) into other elements', () => {
    db.fill({ summary: '<b>bold</b>' });
    expect(byName('summary').innerHTML).toBe('&lt;b&gt;bold&lt;/b&gt;');
    expect(byName('summary').querySelector('b')).toBe(null);
  });

  it('never creates elements from untrusted data', () => {
    db.fill({
      summary:
        '<img src=x onerror="window.__pwned=1"><script>window.__pwned=1</script>',
    });
    expect(byName('summary').children).toHaveLength(0);
    expect(window.__pwned).toBeUndefined();
  });

  it('matches names containing quotes safely', () => {
    document.body.innerHTML = '<input name=\'we"ird\' type="text">';
    db.fill({ 'we"ird': 'ok' });
    expect(document.querySelector('[name="we\\"ird"]').value).toBe('ok');
    expect(() =>
      db.fill({ 'x" onmouseover="alert(1)': 'pwned' }),
    ).not.toThrow();
  });

  it('matches values containing quotes safely', () => {
    document.body.innerHTML = '<input name="code" type="radio" value=\'a"b\'>';
    db.fill({ code: 'a"b' });
    expect(document.querySelector('[name="code"]').checked).toBe(true);
    expect(() => db.fill({ code: 'nope" or "1' })).not.toThrow();
    expect(document.querySelector('[name="code"]').checked).toBe(true);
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

  it('maps other elements through a callback as text', () => {
    const hook = vi.fn((value) => '<i>' + value + '</i>');
    db.fill({ summary: 'hey' }, { summary: hook });
    expect(hook).toHaveBeenCalledWith('hey');
    expect(byName('summary').innerHTML).toBe('&lt;i&gt;hey&lt;/i&gt;');
    expect(byName('summary').querySelector('i')).toBe(null);
  });

  it('leaves unknown names untouched', () => {
    expect(() => db.fill({ missing: 'x' })).not.toThrow();
  });

  it('accepts an empty data object', () => {
    expect(() => db.fill()).not.toThrow();
    expect(() => db.fill({})).not.toThrow();
  });
});
