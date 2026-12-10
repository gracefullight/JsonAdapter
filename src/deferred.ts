import { logAt } from './logger';
import type { JaArgs, JaArgsCarrier, JaDeferred, JaError } from './types';

function isArgsCarrier(value: unknown): value is JaArgsCarrier {
  return (
    value !== null &&
    typeof value === 'object' &&
    Array.isArray((value as JaArgsCarrier).jaArgs)
  );
}

/**
 * toArgs normalizes a settled success value into the (data, status,
 * response) argument array of a deferred callback. Internal request
 * promises carry a jaArgs marker so array-shaped payloads are not
 * mistaken for argument arrays; plain thenable results become their
 * own arguments.
 */
export function toArgs(value: unknown): unknown[] {
  if (isArgsCarrier(value)) {
    return value.jaArgs;
  }
  if (Array.isArray(value)) {
    return value;
  }
  return [value, 'success', undefined];
}

/**
 * toErrorArgs normalizes a rejection reason into the (response, status,
 * cause) argument array of a deferred callback.
 */
export function toErrorArgs(reason: unknown): unknown[] {
  if (isArgsCarrier(reason)) {
    return reason.jaArgs;
  }
  return [null, 'error', reason];
}

/**
 * jaError tags a rejection payload so network failures keep their
 * (response, status, error) shape through catch blocks.
 */
export function jaError(
  response: Response | null,
  status: string,
  cause: unknown,
): JaError {
  const error = (cause instanceof Error ? cause : new Error(status)) as JaError;
  error.jaArgs = [response, status, cause];
  return error;
}

/**
 * toNativeArgs normalizes a thenable into a promise resolving with an
 * arguments array.
 */
export function toNativeArgs(thenable: unknown): Promise<JaArgs> {
  const maybeDeferred = thenable as JaDeferred | null;
  if (maybeDeferred && maybeDeferred.__jaNative) {
    return maybeDeferred.__jaNative;
  }
  return Promise.resolve(thenable).then((value) => toArgs(value));
}

/**
 * tap runs a callback with the spread arguments and logs anything the
 * callback throws or the request rejected with, so optional handlers
 * behave like jQuery's (no unhandled rejections).
 */
export function tap(
  native: Promise<JaArgs>,
  onOk?: (...args: unknown[]) => unknown,
  onErr?: (...args: unknown[]) => unknown,
): void {
  native
    .then(
      onOk ? (value) => onOk.apply(undefined, toArgs(value)) : undefined,
      onErr
        ? (reason) => onErr.apply(undefined, toErrorArgs(reason))
        : undefined,
    )
    .catch((error) => {
      logAt('error', error);
    });
}

/**
 * wrap turns an internal promise (resolving/rejecting with an arguments
 * array) into a jQuery-style deferred.
 */
export function wrap(native: Promise<JaArgs>): JaDeferred {
  let state: 'pending' | 'resolved' | 'rejected' = 'pending';

  native.then(
    () => {
      state = 'resolved';
    },
    () => {
      state = 'rejected';
    },
  );
  // jQuery silently ignores rejections without a fail handler
  native.catch(() => {});

  const deferred = {
    // biome-ignore lint/suspicious/noThenProperty: jQuery-style deferred API
    then(
      onOk?: ((...args: unknown[]) => unknown) | null,
      onErr?: ((...args: unknown[]) => unknown) | null,
    ) {
      return wrap(
        native.then(
          onOk
            ? (value) => onOk.apply(undefined, toArgs(value)) as JaArgs
            : undefined,
          onErr
            ? (reason) => {
                return onErr.apply(undefined, toErrorArgs(reason)) as JaArgs;
              }
            : undefined,
        ) as Promise<JaArgs>,
      );
    },
    catch(onErr?: ((...args: unknown[]) => unknown) | null) {
      return deferred.then(undefined, onErr);
    },
    finally(onFinally?: (() => void) | null) {
      return wrap(
        native.then(
          (args) => {
            if (onFinally) {
              onFinally();
            }
            return args;
          },
          (args) => {
            if (onFinally) {
              onFinally();
            }
            throw args;
          },
        ) as Promise<JaArgs>,
      );
    },
    done(callback: (...args: unknown[]) => unknown) {
      tap(native, callback);
      return deferred;
    },
    fail(callback: (...args: unknown[]) => unknown) {
      tap(native, undefined, callback);
      return deferred;
    },
    always(callback: (...args: unknown[]) => unknown) {
      tap(native, callback, callback);
      return deferred;
    },
    state() {
      return state;
    },
    promise() {
      return deferred;
    },
    __jaNative: native,
  } as JaDeferred;

  return deferred;
}

/**
 * whenAll settles like jQuery $.when: a single thenable resolves with its
 * own arguments, several thenables resolve with an arguments list, and the
 * first failure rejects the whole deferred.
 */
export function whenAll(thenables: unknown[]): JaDeferred {
  const natives = thenables.map(toNativeArgs);
  return wrap(
    new Promise<JaArgs>((resolve, reject) => {
      if (natives.length === 0) {
        resolve([]);
        return;
      }
      if (natives.length === 1) {
        natives[0].then(resolve, reject);
        return;
      }

      let remaining = natives.length;
      const settled: unknown[][] = new Array(natives.length);
      let failed = false;
      natives.forEach((native, index) => {
        native.then(
          (value) => {
            if (failed) {
              return;
            }
            settled[index] = toArgs(value);
            remaining -= 1;
            if (remaining === 0) {
              resolve(settled as unknown as JaArgs);
            }
          },
          (args) => {
            if (failed) {
              return;
            }
            failed = true;
            reject(args);
          },
        );
      });
    }),
  );
}
