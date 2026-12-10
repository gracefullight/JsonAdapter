import { logAt } from './logger';
import { state } from './state';

/**
 * filter queues a dynamic condition for the next get/put/delete call.
 * @deprecated Use the `filter` option of {@link query} (v3) instead.
 * @param col  column name
 * @param sign comparison type (eq, lt, in, btw, like, ...)
 * @param val  comparison value (array for in/btw/notin signs)
 * @param fmt  column formatting hint
 */
export function filter(
  col: string,
  sign: string,
  val?: unknown,
  fmt?: string,
): boolean | undefined {
  if (!(col && sign)) {
    return false;
  }

  if (
    ['btw', 'between', 'in', 'i', 'notin', 'ni'].indexOf(
      String(sign).toLowerCase(),
    ) !== -1
  ) {
    if (!Array.isArray(val)) {
      logAt('warn', 'value must be array');
      return false;
    }
  }

  state.filterArray.push({
    column: col,
    sign: sign,
    value: val === undefined || val === null ? '' : val,
    format: fmt || '',
  });
  return undefined;
}
