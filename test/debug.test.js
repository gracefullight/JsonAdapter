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

describe('db.debug', () => {
  it('is off by default', () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {});
    db.log('quiet');
    expect(log).not.toHaveBeenCalled();
  });

  it('enables logging with true or 1', () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {});

    db.debug(1);
    db.log('enabled-by-one');
    expect(log).toHaveBeenCalledTimes(1);
    expect(String(log.mock.calls[0][0])).toContain('enabled-by-one');

    db.debug(true);
    db.log('enabled-by-true');
    expect(log).toHaveBeenCalledTimes(2);
  });

  it('disables logging with false or a number other than 1', () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {});

    db.debug(true);
    db.debug(false);
    db.log('after-false');
    expect(log).not.toHaveBeenCalled();

    db.debug(true);
    db.debug(0);
    db.log('after-zero');
    expect(log).not.toHaveBeenCalled();
  });

  it('keeps the current mode for other argument types', () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {});

    db.debug('yes');
    db.log('still-off');
    expect(log).not.toHaveBeenCalled();

    db.debug(true);
    db.debug('no');
    db.log('still-on');
    expect(log).toHaveBeenCalledTimes(1);
  });

  it('does not log server calls while off', () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {});
    db.get({ host: 'h', name: 'n', param: [] });
    expect(log).not.toHaveBeenCalled();
  });

  it('logs server calls while on', () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {});
    db.debug(true);
    db.get({ host: 'h', name: 'n', param: [] });
    expect(
      log.mock.calls.some((call) =>
        String(call[0]).includes('JsonAdapter::get'),
      ),
    ).toBe(true);
  });
});
