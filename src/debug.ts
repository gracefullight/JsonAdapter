import { state } from './state';

function dateFormatter(d: Date): string {
  return (
    d.getFullYear() +
    '.' +
    (d.getMonth() + 1) +
    '.' +
    d.getDate() +
    ' ' +
    d.getHours() +
    ':' +
    d.getMinutes() +
    ':' +
    d.getSeconds() +
    '.' +
    d.getMilliseconds()
  );
}

export function dbLog(msg: unknown): void {
  if (state.debugMode) {
    console.log('[' + dateFormatter(new Date()) + '] ' + msg);
  }
}

export function debug(bool: boolean | number): void {
  if (typeof bool === 'boolean') {
    state.debugMode = bool;
  } else if (typeof bool === 'number') {
    state.debugMode = bool === 1;
  }
}

export function log(d: unknown): void {
  dbLog(d);
}
