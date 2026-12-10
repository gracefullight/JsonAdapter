import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { freshDb, spyFetch } from './helpers.js';

let db;

beforeEach(async () => {
  db = await freshDb();
  spyFetch();
});

afterEach(() => {
  vi.restoreAllMocks();
});

describe('log levels', () => {
  it('defaults to silent so nothing is logged with debug off (legacy behavior)', () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {});
    const info = vi.spyOn(console, 'info').mockImplementation(() => {});
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    const error = vi.spyOn(console, 'error').mockImplementation(() => {});

    db.log('manual');
    db.get({ host: 'h', name: 'n', param: [] });
    db.filter('id', 'in', 1);

    expect(log).not.toHaveBeenCalled();
    expect(info).not.toHaveBeenCalled();
    expect(warn).not.toHaveBeenCalled();
    expect(error).not.toHaveBeenCalled();
    expect(db.getLogLevel()).toBe('silent');
  });

  it('setLogLevel and getLogLevel control the active level', () => {
    expect(db.getLogLevel()).toBe('silent');
    expect(db.setLogLevel('warn')).toBe('warn');
    expect(db.getLogLevel()).toBe('warn');
  });

  it('emits debug logs only at debug level', () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {});

    db.setLogLevel('info');
    db.log('hidden');
    db.get({ host: 'h', name: 'q', param: [] });
    expect(log).not.toHaveBeenCalled();

    db.setLogLevel('debug');
    db.log('visible');
    db.get({ host: 'h', name: 'q', param: [] });
    expect(log.mock.calls.some((c) => String(c[0]).includes('visible'))).toBe(
      true,
    );
    expect(
      log.mock.calls.some((c) => String(c[0]).includes('JsonAdapter::get')),
    ).toBe(true);
  });
  it('emits info logs at info but not at warn', () => {
    const info = vi.spyOn(console, 'info').mockImplementation(() => {});

    db.setLogLevel('warn');
    db.promise.set([{}]);
    expect(info).not.toHaveBeenCalled();

    db.setLogLevel('info');
    db.promise.set([{}]);
    expect(info).toHaveBeenCalledTimes(1);
    expect(String(info.mock.calls[0][0])).toContain('promise Array setting!!');
  });
  it('emits warn logs at warn but not at error', () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});

    db.setLogLevel('error');
    db.filter('id', 'in', 1);
    expect(warn).not.toHaveBeenCalled();

    db.setLogLevel('warn');
    db.filter('id', 'in', 1);
    expect(warn).toHaveBeenCalledTimes(1);
    expect(String(warn.mock.calls[0][0])).toContain('value must be array');
  });

  it('emits error logs at error but not at silent', () => {
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});

    db.setLogLevel('silent');
    db.promise.start();
    db.promise.result([[{ code: 0 }, 'error', { status: 500 }]]);
    expect(errorSpy).not.toHaveBeenCalled();

    db.setLogLevel('error');
    db.promise.start();
    db.promise.result([[{ code: 0 }, 'error', { status: 500 }]]);
    expect(errorSpy).toHaveBeenCalled();
    expect(
      errorSpy.mock.calls.some((c) => String(c[0]).includes('promise error')),
    ).toBe(true);
  });
  it('keeps debug(true) and debug(false) compatibility', () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {});

    db.debug(true);
    expect(db.getLogLevel()).toBe('debug');
    db.log('on');
    expect(log).toHaveBeenCalledTimes(1);

    db.debug(false);
    expect(db.getLogLevel()).toBe('silent');
    db.log('off');
    expect(log).toHaveBeenCalledTimes(1);
  });

  it('keeps numeric debug(1) and debug(0) compatibility', () => {
    db.debug(1);
    expect(db.getLogLevel()).toBe('debug');
    db.debug(0);
    expect(db.getLogLevel()).toBe('silent');
  });

  it('ignores invalid level values and keeps current level', () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});

    db.setLogLevel('warn');
    const before = db.getLogLevel();
    const result = db.setLogLevel('verbose');

    expect(result).toBe('warn');
    expect(db.getLogLevel()).toBe(before);
    expect(warn).toHaveBeenCalledTimes(1);
    expect(String(warn.mock.calls[0][0])).toContain(
      'invalid log level ignored',
    );
    expect(String(warn.mock.calls[0][0])).toContain('verbose');
  });
  it('does not warn on invalid level when current level disallows warn', () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});

    db.setLogLevel('error');
    db.setLogLevel('verbose');
    expect(db.getLogLevel()).toBe('error');
    expect(warn).not.toHaveBeenCalled();

    db.setLogLevel('silent');
    db.setLogLevel('nope');
    expect(db.getLogLevel()).toBe('silent');
    expect(warn).not.toHaveBeenCalled();
  });
});
