export interface JaParams {
  /** backend host id */
  host?: string | number;
  /** query name declared in the backend adapter */
  name?: string;
  /** positional query parameters */
  param?: unknown[];
  /** enable server paging: true for page 1 at the adapter's default size, or { page, size } */
  paging?: boolean | { page?: number; size?: number };
  /** ask the backend to decode the payload */
  decode?: boolean;
  /** use the custom query type (getDBCust) on get */
  type?: 'custom' | (string & {});
  [key: string]: unknown;
}

export interface JaDeferred<T = unknown> {
  then<TResult = unknown>(
    onFulfilled?:
      | ((...args: unknown[]) => TResult | PromiseLike<TResult>)
      | null,
    onRejected?:
      | ((...args: unknown[]) => TResult | PromiseLike<TResult>)
      | null,
  ): JaDeferred<TResult>;
  catch<TResult = unknown>(
    onRejected?:
      | ((...args: unknown[]) => TResult | PromiseLike<TResult>)
      | null,
  ): JaDeferred<T | TResult>;
  finally(onFinally?: (() => void) | null): JaDeferred<T>;
  /** jQuery-style success handler; the deferred itself is returned */
  done(callback: (...args: unknown[]) => unknown): JaDeferred<T>;
  /** jQuery-style failure handler; the deferred itself is returned */
  fail(callback: (...args: unknown[]) => unknown): JaDeferred<T>;
  /** jQuery-style handler running on both outcomes */
  always(callback: (...args: unknown[]) => unknown): JaDeferred<T>;
  state(): 'pending' | 'resolved' | 'rejected';
  promise(): JaDeferred<T>;
  /** @internal native promise carrying the arguments array */
  __jaNative?: Promise<JaArgs>;
}

export interface JaUploadOptions {
  /** id of the file input element */
  target: string;
  /** upload destination folder, required */
  folder: string;
  /** mime group checked server side */
  type?: 'image' | 'video' | 'document' | 'excel' | (string & {});
  /** maximum file size in MB */
  size?: number;
  /** maximum [width, height] in pixels for images */
  pixel?: [number, number];
}

export interface JaFilter {
  column: string;
  sign: string;
  value: unknown;
  format: string;
}

export interface JaArgsCarrier {
  jaArgs: unknown[];
}

export type JaArgs = unknown[] | JaArgsCarrier;

export interface JaError extends Error {
  jaArgs: unknown[];
}
