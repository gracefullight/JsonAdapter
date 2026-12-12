/**
 * JsonAdapterError is the rejection type of every v3 call.
 *
 * A non-2xx response fills status, code, title and detail from the
 * RFC 9457 problem details body and keeps the Response in `response`.
 * Transport failures use status 0 with the codes:
 * - network_error: fetch itself failed
 * - timeout: the request ran past its timeout
 * - aborted: the caller's AbortSignal fired
 * - bad_response: the body was not valid JSON
 * - config_error: no endpoint was configured and none could be detected
 */
export class JsonAdapterError extends Error {
  /** HTTP status, or 0 for transport failures */
  readonly status: number;
  /** stable machine-readable code (problem `code`, or a transport code) */
  readonly code: string;
  /** short human-readable summary */
  readonly title: string;
  /** optional diagnostic detail */
  readonly detail?: string;
  /**
   * Batch failures only: the zero-based index of the failing step, from the
   * problem body's `step` field. Undefined for every other failure.
   */
  readonly step?: number;
  /**
   * The X-Request-Id the server answered with (contract B.8), read from the
   * response header. Undefined when the header is not readable — a
   * cross-origin response that does not expose it, or a transport failure.
   */
  readonly requestId?: string;
  /** the response for HTTP errors; undefined for transport failures */
  readonly response?: Response;

  constructor(
    message: string,
    init: {
      status?: number;
      code?: string;
      title?: string;
      detail?: string;
      step?: number;
      requestId?: string;
      response?: Response;
    },
  ) {
    super(message);
    this.name = 'JsonAdapterError';
    this.status = init.status ?? 0;
    this.code = init.code ?? 'network_error';
    this.title = init.title ?? message;
    this.detail = init.detail;
    this.step = init.step;
    this.requestId = init.requestId;
    this.response = init.response;
  }
}

/** The subset of the problem details body the client reads. */
export interface ProblemDetails {
  title?: string;
  status?: number;
  code?: string;
  detail?: string;
  /** Batch failures only: the zero-based failing step index. */
  step?: number;
}

/**
 * Reads the X-Request-Id response header when the response exposes it
 * (contract B.8). A cross-origin response only exposes it when the site
 * sends `Access-Control-Expose-Headers: X-Request-Id`; anything unreadable
 * (no headers object, a throwing getter, an absent header) yields
 * undefined, exactly like a transport failure.
 */
export function responseRequestId(response: Response): string | undefined {
  try {
    const value = response.headers?.get?.('X-Request-Id');
    return value ? value : undefined;
  } catch {
    return undefined;
  }
}

/**
 * problemError maps a non-2xx response and its parsed problem body to a
 * JsonAdapterError.
 */
export function problemError(
  response: Response,
  problem: ProblemDetails | null,
): JsonAdapterError {
  const status = response.status;
  const code = problem?.code || 'http_' + status;
  const title = problem?.title || response.statusText || 'HTTP ' + status;
  return new JsonAdapterError(title, {
    status,
    code,
    title,
    detail: problem?.detail,
    step: problem?.step,
    requestId: responseRequestId(response),
    response,
  });
}

/**
 * errorResponse reads a problem details body, tolerating a non-JSON or
 * empty error body (the status still decides the error).
 */
export async function errorResponse(
  response: Response,
): Promise<ProblemDetails | null> {
  try {
    const body = (await response.json()) as unknown;
    if (body && typeof body === 'object') {
      return body as ProblemDetails;
    }
    return null;
  } catch {
    return null;
  }
}

/** transportError builds the status-0 errors. */
export function transportError(
  code: 'network_error' | 'timeout' | 'aborted' | 'bad_response',
  message: string,
  cause?: unknown,
): JsonAdapterError {
  const error = new JsonAdapterError(message, {
    status: 0,
    code,
    title: message,
  });
  if (cause !== undefined) {
    (error as { cause?: unknown }).cause = cause;
  }
  return error;
}
