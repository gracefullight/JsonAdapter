import type { ProblemDetails } from './error';
import {
  errorResponse,
  problemError,
  responseRequestId,
  transportError,
} from './error';
import {
  credentialsMode,
  defaultTimeout,
  fetchImpl,
  resolveHeaders,
} from './settings';

/** Every v3 request carries this header. */
export const VERSION_HEADER = { 'X-JA-Version': '3' };

/** The request-id header name, both directions (contract B.8). */
export const REQUEST_ID_HEADER = 'X-Request-Id';

/**
 * The X-Request-Id header for a caller-supplied request id, or undefined
 * when the call carries none. The server validates the shape (1 to 64
 * characters from `A-Z a-z 0-9 . _ -`): anything else is ignored there and
 * a generated id answers instead (contract B.8).
 */
export function requestIdHeaders(
  requestId: string | undefined,
): Record<string, string> | undefined {
  return requestId === undefined
    ? undefined
    : { [REQUEST_ID_HEADER]: requestId };
}

/**
 * sendWithReplay result: the parsed body plus whether the response was an
 * idempotency replay (the `Idempotency-Replayed: true` response header,
 * contract B.2.4).
 */
export interface SendResult<T> {
  body: T;
  replayed: boolean;
  /**
   * The X-Request-Id the server answered with (contract B.8), read from the
   * response header; undefined when the header is not readable.
   */
  requestId?: string;
}

interface TransportOptions {
  method: 'GET' | 'POST';
  url: string;
  body?: BodyInit;
  contentType?: string;
  signal?: AbortSignal;
  timeout?: number;
  /** extra per-request headers (e.g. upload-specific ones) */
  headers?: Record<string, string>;
  /** caller-supplied request id (contract B.8), sent as X-Request-Id */
  requestId?: string;
}

/**
 * send performs one v3 request and resolves with the parsed JSON body.
 * Any failure rejects with a JsonAdapterError: HTTP errors carry the
 * problem details, transport failures use status 0.
 */
export async function send<T>(options: TransportOptions): Promise<T> {
  const { body } = await sendWithReplay<T>(options);
  return body;
}

/**
 * sendWithReplay is send plus the replay flag: it resolves with the parsed
 * body and whether the response carried `Idempotency-Replayed: true`
 * (contract B.2.4), for callers that pass an idempotencyKey.
 */
export async function sendWithReplay<T>(
  options: TransportOptions,
): Promise<SendResult<T>> {
  const headers: Record<string, string> = {
    Accept: 'application/json',
    ...VERSION_HEADER,
    ...(await resolveHeaders()),
    ...(options.headers || {}),
    ...requestIdHeaders(options.requestId),
  };
  if (options.contentType) {
    headers['Content-Type'] = options.contentType;
  }

  const timeout = options.timeout ?? defaultTimeout();
  const controller = new AbortController();
  let timedOut = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const onAbort = () => controller.abort();
  if (options.signal) {
    if (options.signal.aborted) {
      throw transportError('aborted', 'The request was aborted.');
    }
    options.signal.addEventListener('abort', onAbort);
  }
  if (timeout !== undefined && timeout > 0) {
    timer = setTimeout(() => {
      timedOut = true;
      controller.abort();
    }, timeout);
  }

  const cleanup = () => {
    if (timer !== undefined) {
      clearTimeout(timer);
    }
    if (options.signal) {
      options.signal.removeEventListener('abort', onAbort);
    }
  };
  const timeoutError = (cause?: unknown) =>
    transportError(
      'timeout',
      'The request timed out after ' + timeout + ' ms.',
      cause,
    );
  const abortedError = (cause?: unknown) =>
    transportError('aborted', 'The request was aborted.', cause);

  let response: Response;
  try {
    response = await fetchImpl()(options.url, {
      method: options.method,
      headers,
      body: options.body,
      credentials: credentialsMode(),
      signal: controller.signal,
    });
  } catch (error) {
    cleanup();
    if (timedOut) {
      throw timeoutError(error);
    }
    if (options.signal?.aborted) {
      throw abortedError(error);
    }
    throw transportError(
      'network_error',
      error instanceof Error ? error.message : 'Network request failed.',
      error,
    );
  }

  // The timeout keeps running while the body is read: a server that sends
  // headers and then stalls must not hang the caller past its deadline.
  if (!response.ok) {
    let problem: ProblemDetails | null;
    try {
      problem = await errorResponse(response);
    } finally {
      cleanup();
    }
    if (timedOut) {
      throw timeoutError();
    }
    if (options.signal?.aborted) {
      throw abortedError();
    }
    throw problemError(response, problem);
  }

  const replayed = response.headers?.get('Idempotency-Replayed') === 'true';
  try {
    return {
      body: (await response.json()) as T,
      replayed,
      requestId: responseRequestId(response),
    };
  } catch (error) {
    if (timedOut) {
      throw timeoutError(error);
    }
    if (options.signal?.aborted) {
      throw abortedError(error);
    }
    throw transportError(
      'bad_response',
      'The server response was not valid JSON.',
      error,
    );
  } finally {
    cleanup();
  }
}
