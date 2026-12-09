import { beforeEach, describe, expect, it, vi } from 'vitest';
import { flush, freshDb, spyAjax } from './helpers.js';

let db;
let ajax;

beforeEach(() => {
  db = freshDb();
  ajax = spyAjax();
  document.body.innerHTML = '';
});

describe('db.file.upload', () => {
  it('does nothing without target or folder', () => {
    db.file.upload({}, () => {});
    db.file.upload({ target: 'avatar' }, () => {});
    db.file.upload({ folder: '/upload/' }, () => {});
    expect(ajax.calls).toHaveLength(0);
  });

  it('uploads the selected file via FormData on change (HTML5)', async () => {
    document.body.innerHTML = '<input id="avatar" type="file">';
    const input = document.getElementById('avatar');
    const file = new window.File(['hello'], 'me.png', { type: 'image/png' });
    Object.defineProperty(input, 'files', { value: [file], configurable: true });

    const callback = vi.fn();
    db.file.upload(
      { target: 'avatar', folder: '/upload/u/', type: 'image', size: 10, pixel: [300, 400] },
      callback,
    );

    input.dispatchEvent(new window.Event('change'));

    expect(ajax.calls).toHaveLength(1);
    const settings = ajax.calls[0];
    expect(settings.url).toBe('http://localhost/js/upload.php');
    expect(settings.method).toBe('post');
    expect(settings.dataType).toBe('json');
    expect(settings.contentType).toBe(false);
    expect(settings.processData).toBe(false);

    const form = settings.data;
    expect(form).toBeInstanceOf(window.FormData);
    expect(form.get('file')).toBe(file);
    expect(form.get('folder')).toBe('/upload/u/');
    expect(form.get('type')).toBe('image');
    expect(form.get('size')).toBe('10');
    expect(form.get('width')).toBe('300');
    expect(form.get('height')).toBe('400');

    ajax.deferreds[0].resolve({ code: 1, data: 'uploaded' });
    await flush();
    expect(callback).toHaveBeenCalledWith({ code: 1, data: 'uploaded' });
  });

  it('omits optional form fields when not configured', () => {
    document.body.innerHTML = '<input id="doc" type="file">';
    const input = document.getElementById('doc');
    const file = new window.File(['a'], 'a.txt', { type: 'text/plain' });
    Object.defineProperty(input, 'files', { value: [file], configurable: true });

    db.file.upload({ target: 'doc', folder: '/upload/d/' }, () => {});
    input.dispatchEvent(new window.Event('change'));

    const form = ajax.calls[0].data;
    expect(form.get('type')).toBe(null);
    expect(form.get('size')).toBe(null);
    expect(form.get('width')).toBe(null);
    expect(form.get('height')).toBe(null);
  });

  it('does not call the callback when the upload fails', async () => {
    document.body.innerHTML = '<input id="doc" type="file">';
    const input = document.getElementById('doc');
    const file = new window.File(['a'], 'a.txt', { type: 'text/plain' });
    Object.defineProperty(input, 'files', { value: [file], configurable: true });

    const callback = vi.fn();
    db.file.upload({ target: 'doc', folder: '/upload/d/' }, callback);
    input.dispatchEvent(new window.Event('change'));

    ajax.deferreds[0].reject({}, 'error', new Error('boom'));
    await flush();
    expect(callback).not.toHaveBeenCalled();
  });
});

describe('db.file.delete', () => {
  it('is a no-op today', () => {
    const callback = vi.fn();
    expect(() => db.file.delete('a.png', callback)).not.toThrow();
    expect(callback).not.toHaveBeenCalled();
  });
});
