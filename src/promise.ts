import { whenAll } from './deferred';
import { logAt } from './logger';
import { state } from './state';
import type { JaDeferred } from './types';

/**
 * @deprecated Collect v3 requests with `Promise.all` instead.
 */
export const promise = {
  start(): void {
    state.promiseMode = true;
    state.promiseArray = [];
    state.promiseCount = 0;
  },
  /**
   * ends the promise session and returns a deferred that settles once
   * every collected request has settled.
   */
  end(): JaDeferred {
    state.promiseMode = false;
    const pending = state.promiseArray;
    state.promiseArray = [];
    state.promiseCount = pending.length;
    return whenAll(pending);
  },
  /**
   * inspects the $.when-style arguments of an end() callback.
   * @param args    the callback arguments
   * @param parsing when true returns the parsed data set
   */
  result(args: ArrayLike<unknown>, parsing?: boolean): boolean | unknown[] {
    const parse = typeof parsing === 'boolean' ? parsing : false;

    let successFlag = true;
    const lengthFlag = state.promiseCount === 1;
    const entries = (
      lengthFlag ? [args] : Array.prototype.slice.call(args)
    ) as ArrayLike<unknown>[];

    const resultArr: unknown[] = [];
    for (let i = 0; i < entries.length; i++) {
      const entry = entries[i] as unknown[];
      const data = entry[0] as { code?: unknown } | undefined;
      const status = entry[1];
      const xhr = entry[2];
      if (status !== 'success' || !data?.code) {
        successFlag = false;
        logAt('error', 'promise error : ' + i);
        logAt('error', xhr);
        break;
      }

      if (parse) {
        resultArr.push(data);
      }
    }
    return parse ? resultArr : successFlag;
  },
  /**
   * set overrides the collected promise array, for hand-rolled requests.
   */
  set(pArray: unknown[]): void {
    if (pArray && Array.isArray(pArray)) {
      logAt('info', 'promise Array setting!!');
      // Accept plain thenables/deferreds as stored by callers.
      state.promiseArray = pArray as JaDeferred[];
    }
  },
};
