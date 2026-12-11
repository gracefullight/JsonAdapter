import { beforeEach, describe, expect, it, vi } from 'vitest';
import { flush, freshDb, jsonResponse, spyFetch } from './helpers.js';

let db;
let fetchMock;

beforeEach(async () => {
  db = await freshDb();
  fetchMock = spyFetch();
  document.body.innerHTML = '';
});

describe('db.file.upload', () => {
  it('does nothing without target or folder', () => {
    db.file.upload({}, () => {});
    db.file.upload({ target: 'avatar' }, () => {});
    db.file.upload({ folder: '/upload/' }, () => {});
    expect(fetchMock.calls).toHaveLength(0);
  });

  it('does nothing when the target element is missing', () => {
    db.file.upload({ target: 'missing', folder: '/upload/' }, () => {});
    document.body.innerHTML = '<input id="avatar" type="file">';
    db.file.upload({ target: 'missing', folder: '/upload/' }, () => {});
    document.body.dispatchEvent(new window.Event('change'));
    expect(fetchMock.calls).toHaveLength(0);
  });

  it('uploads the selected file via FormData on change (HTML5)', async () => {
    document.body.innerHTML = '<input id="avatar" type="file">';
    const input = document.getElementById('avatar');
    const file = new window.File(['hello'], 'me.png', { type: 'image/png' });
    Object.defineProperty(input, 'files', {
      value: [file],
      configurable: true,
    });

    const callback = vi.fn();
    db.file.upload(
      {
        target: 'avatar',
        folder: '/upload/u/',
        type: 'image',
        size: 10,
        pixel: [300, 400],
      },
      callback,
    );

    input.dispatchEvent(new window.Event('change'));

    expect(fetchMock.calls).toHaveLength(1);
    const { url, options } = fetchMock.calls[0];
    expect(url).toBe('http://localhost/js/upload.php');
    expect(options.method).toBe('post');
    expect(options.headers['X-JA-Version']).toBe('2');

    const form = options.body;
    expect(form).toBeInstanceOf(window.FormData);
    expect(form.get('file')).toBe(file);
    expect(form.get('folder')).toBe('/upload/u/');
    expect(form.get('type')).toBe('image');
    expect(form.get('size')).toBe('10');
    expect(form.get('width')).toBe('300');
    expect(form.get('height')).toBe('400');

    fetchMock.responses[0].resolve(jsonResponse({ code: 1, data: 'uploaded' }));
    await flush();
    expect(callback).toHaveBeenCalledWith({ code: 1, data: 'uploaded' });
  });

  it('omits optional form fields when not configured', () => {
    document.body.innerHTML = '<input id="doc" type="file">';
    const input = document.getElementById('doc');
    const file = new window.File(['a'], 'a.txt', { type: 'text/plain' });
    Object.defineProperty(input, 'files', {
      value: [file],
      configurable: true,
    });

    db.file.upload({ target: 'doc', folder: '/upload/d/' }, () => {});
    input.dispatchEvent(new window.Event('change'));

    const form = fetchMock.calls[0].options.body;
    expect(form.get('type')).toBe(null);
    expect(form.get('size')).toBe(null);
    expect(form.get('width')).toBe(null);
    expect(form.get('height')).toBe(null);
  });

  it('does not call the callback when the upload fails', async () => {
    document.body.innerHTML = '<input id="doc" type="file">';
    const input = document.getElementById('doc');
    const file = new window.File(['a'], 'a.txt', { type: 'text/plain' });
    Object.defineProperty(input, 'files', {
      value: [file],
      configurable: true,
    });

    const callback = vi.fn();
    db.file.upload({ target: 'doc', folder: '/upload/d/' }, callback);
    input.dispatchEvent(new window.Event('change'));

    fetchMock.responses[0].reject(new TypeError('Failed to fetch'));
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
