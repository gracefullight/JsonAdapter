import { getLogLevel, logAt, resetLogLevel, setLogLevel } from './logger';
import type { LogLevel } from './logger';

export type { LogLevel } from './logger';

export function dbLog(msg: unknown): void {
  logAt('debug', msg);
}

/**
 * Enables or disables debug logging.
 * @deprecated Use `setLogLevel()` instead. `debug(true)` maps to level `debug`;
 * `debug(false)` restores the default level.
 */
export function debug(bool: boolean | number): void {
  if (typeof bool === 'boolean') {
    if (bool) {
      setLogLevel('debug');
    } else {
      resetLogLevel();
    }
    return;
  }
  if (typeof bool === 'number') {
    if (bool === 1) {
      setLogLevel('debug');
    } else {
      resetLogLevel();
    }
  }
}

export function log(d: unknown): void {
  logAt('debug', d);
}

export { getLogLevel, setLogLevel };
