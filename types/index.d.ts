/**
 * JsonAdapter type declarations.
 * The global `db` namespace members are exported individually; the UMD
 * build attaches them to `window.db`.
 */

export as namespace db;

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

export interface JaDeferred {
  then<TResult = unknown>(
    onFulfilled?: ((...args: any[]) => TResult) | null | undefined,
    onRejected?: ((...args: any[]) => TResult) | null | undefined,
  ): JaDeferred;
  catch(
    onRejected?: ((...args: any[]) => unknown) | null | undefined,
  ): JaDeferred;
  finally(onFinally?: (() => void) | null | undefined): JaDeferred;
  /** jQuery-style success handler; the deferred itself is returned */
  done(callback: (...args: any[]) => unknown): JaDeferred;
  /** jQuery-style failure handler; the deferred itself is returned */
  fail(callback: (...args: any[]) => unknown): JaDeferred;
  /** jQuery-style handler running on both outcomes */
  always(callback: (...args: any[]) => unknown): JaDeferred;
  state(): 'pending' | 'resolved' | 'rejected';
  promise(): JaDeferred;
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

/** SELECT queries. */
declare function get(params: JaParams, url?: string): JaDeferred;
/** INSERT queries. */
declare function post(params: JaParams, url?: string): JaDeferred;
/** UPDATE queries. */
declare function put(params: JaParams, url?: string): JaDeferred;
/** DELETE queries. */
declare function del(params: JaParams, url?: string): JaDeferred;

/**
 * Queues a dynamic condition for the next get/put/delete call.
 * Returns false when the arguments are invalid.
 */
declare function filter(
  column: string,
  sign: string,
  value?: unknown,
  format?: string,
): boolean | undefined;

/** Turns debug logging on or off (1/0 also accepted). */
declare function debug(enabled: boolean | number): void;

/** Logs a message when debug mode is on. */
declare function log(message: unknown): void;

declare const promise: {
  /** starts collecting requests */
  start(): void;
  /** ends the session and returns a $.when-style combined deferred */
  end(): JaDeferred;
  /**
   * inspects the end() callback arguments.
   * Returns a success flag, or the parsed data set when parsing is true.
   */
  result(args: ArrayLike<unknown>, parsing?: boolean): boolean | unknown[];
  /** overrides the collected promise array with hand-rolled requests */
  set(promises: unknown[]): void;
};

declare const file: {
  /** uploads the first file of the target input as multipart form data */
  upload(options: JaUploadOptions, callback: (result: any) => void): void;
  /** not implemented yet */
  delete(fileName: string, callback?: (result: any) => void): void;
};

/**
 * Writes a data object into matching named form controls.
 * Values are written as text, never as HTML.
 */
declare function fill(
  data: Record<string, unknown>,
  hooks?: Record<string, (value: any) => unknown>,
  postProcessOnly?: boolean,
): void;

declare const format: {
  /**
   * Merges two result sets on a shared column.
   * When omit is set, the select columns are excluded instead.
   */
  innerJoin<T extends Record<string, unknown>>(
    left: T[],
    right: T[],
    by: keyof T & string,
    select?: string[],
    omit?: boolean | number,
  ): T[];
};

export {
  debug,
  del as delete,
  file,
  fill,
  filter,
  format,
  get,
  log,
  post,
  promise,
  put,
};
