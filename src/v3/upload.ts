import { JsonAdapterError, problemError, responseRequestId, transportError } from './error';
import {
  credentialsMode,
  defaultTimeout,
  fetchImpl,
  resolveHeaders,
  uploadEndpoint,
} from './settings';
import { VERSION_HEADER, requestIdHeaders } from './transport';
import type { UploadOptions, UploadResult } from './types';

type UploadSource = File | Blob | HTMLInputElement;

function sourceFile(source: UploadSource): File | Blob | undefined {
  if (
    typeof HTMLInputElement !== 'undefined' &&
    source instanceof HTMLInputElement
  ) {
    return source.files && source.files.length > 0
      ? source.files[0]
      : undefined;
  }
  return source as File | Blob;
}

function buildFormData(file: File | Blob, options: UploadOptions): FormData {
  const form = new FormData();
  if (typeof File !== 'undefined' && file instanceof File) {
    form.append('file', file);
  } else {
    form.append('file', file, 'upload');
  }
  form.append('folder', options.folder);
  if (options.type) {
    form.append('type', options.type);
  }
  return form;
}

function parseJson<T>(text: string): T | undefined {
  try {
    return JSON.parse(text) as T;
  } catch {
    return undefined;
  }
}

/**
 * upload posts a file as multipart form data and resolves with the stored
 * file information. With onProgress it uses XMLHttpRequest to observe the
 * upload, otherwise plain fetch.
 */
export function upload(
  source: UploadSource,
  options: UploadOptions,
): Promise<UploadResult> {
  const file = sourceFile(source);
  if (!file) {
    return Promise.reject(
      new JsonAdapterError('No file selected for upload.', {
        status: 0,
        code: 'bad_request',
        title: 'No file selected',
      }),
    );
  }
  const endpoint = uploadEndpoint();
  const form = buildFormData(file, options);

  if (options.onProgress) {
    return uploadWithProgress(endpoint, form, options);
  }
  return uploadWithFetch(endpoint, form, options);
}

async function uploadWithFetch(
  endpoint: string,
  form: FormData,
  options: UploadOptions,
): Promise<UploadResult> {
  const headers: Record<string, string> = {
    Accept: 'application/json',
    ...VERSION_HEADER,
    ...(await resolveHeaders()),
    ...requestIdHeaders(options.requestId),
  };
  const timeout = defaultTimeout();
  const controller = new AbortController();
  const onAbort = () => controller.abort();
  let timedOut = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  if (options.signal) {
    if (options.signal.aborted) {
      throw transportError('aborted', 'The upload was aborted.');
    }
    options.signal.addEventListener('abort', onAbort);
  }
  if (timeout !== undefined && timeout > 0) {
    timer = setTimeout(() => {
      timedOut = true;
      controller.abort();
    }, timeout);
  }

  let response: Response;
  try {
    response = await fetchImpl()(endpoint, {
      method: 'POST',
      headers,
      body: form,
      credentials: credentialsMode(),
      signal: controller.signal,
    });
  } catch (error) {
    if (timedOut) {
      throw transportError('timeout', 'The upload timed out.', error);
    }
    if (options.signal?.aborted) {
      throw transportError('aborted', 'The upload was aborted.', error);
    }
    throw transportError(
      'network_error',
      error instanceof Error ? error.message : 'Upload failed.',
      error,
    );
  } finally {
    if (timer !== undefined) {
      clearTimeout(timer);
    }
    if (options.signal) {
      options.signal.removeEventListener('abort', onAbort);
    }
  }

  if (!response.ok) {
    let problem = null;
    try {
      problem = await response.json();
    } catch {
      problem = null;
    }
    throw problemError(response, problem);
  }
  try {
    const body = (await response.json()) as UploadResult;
    return { ...body, requestId: responseRequestId(response) };
  } catch (error) {
    throw transportError(
      'bad_response',
      'The upload response was not valid JSON.',
      error,
    );
  }
}

function uploadWithProgress(
  endpoint: string,
  form: FormData,
  options: UploadOptions,
): Promise<UploadResult> {
  const onProgress = options.onProgress as NonNullable<
    UploadOptions['onProgress']
  >;
  return resolveHeaders().then(
    (extra) =>
      new Promise<UploadResult>((resolve, reject) => {
        const xhr = new XMLHttpRequest();
        xhr.open('POST', endpoint);
        xhr.withCredentials = credentialsMode() === 'include';
        xhr.setRequestHeader('Accept', 'application/json');
        xhr.setRequestHeader('X-JA-Version', VERSION_HEADER['X-JA-Version']);
        for (const key of Object.keys(extra)) {
          xhr.setRequestHeader(key, extra[key]);
        }
        const requestIdHeader = requestIdHeaders(options.requestId);
        if (requestIdHeader) {
          xhr.setRequestHeader('X-Request-Id', requestIdHeader['X-Request-Id']);
        }

        if (xhr.upload) {
          xhr.upload.onprogress = (event: ProgressEvent) => {
            const total = event.total || 0;
            onProgress({
              loaded: event.loaded,
              total,
              percent: total > 0 ? Math.round((event.loaded / total) * 100) : 0,
            });
          };
        }

        const onAbort = () => xhr.abort();
        const timeout = defaultTimeout();
        let timer: ReturnType<typeof setTimeout> | undefined;
        let timedOut = false;
        if (timeout !== undefined && timeout > 0) {
          timer = setTimeout(() => {
            timedOut = true;
            xhr.abort();
          }, timeout);
        }
        if (options.signal) {
          if (options.signal.aborted) {
            reject(transportError('aborted', 'The upload was aborted.'));
            return;
          }
          options.signal.addEventListener('abort', onAbort);
        }
        const cleanup = () => {
          if (timer !== undefined) {
            clearTimeout(timer);
          }
          if (options.signal) {
            options.signal.removeEventListener('abort', onAbort);
          }
        };

        xhr.onload = () => {
          cleanup();
          const problem = parseJson<{
            title?: string;
            code?: string;
            detail?: string;
          }>(xhr.responseText);
          let xhrRequestId: string | undefined;
          try {
            xhrRequestId = xhr.getResponseHeader('X-Request-Id') || undefined;
          } catch {
            xhrRequestId = undefined;
          }
          const response = {
            ok: xhr.status >= 200 && xhr.status < 300,
            status: xhr.status,
            statusText: xhr.statusText,
            headers: {
              get: (name: string) =>
                name.toLowerCase() === 'x-request-id' ? (xhrRequestId ?? null) : null,
            },
          } as unknown as Response;
          if (!response.ok) {
            reject(problemError(response, problem || null));
            return;
          }
          const body = parseJson<UploadResult>(xhr.responseText);
          if (body === undefined) {
            reject(
              transportError(
                'bad_response',
                'The upload response was not valid JSON.',
              ),
            );
            return;
          }
          let xhrRequestId: string | undefined;
          try {
            xhrRequestId = xhr.getResponseHeader('X-Request-Id') || undefined;
          } catch {
            xhrRequestId = undefined;
          }
          resolve({ ...body, requestId: xhrRequestId });
        };
        xhr.onerror = () => {
          cleanup();
          reject(transportError('network_error', 'Upload failed.'));
        };
        xhr.onabort = () => {
          cleanup();
          if (timedOut) {
            reject(transportError('timeout', 'The upload timed out.'));
          } else {
            reject(transportError('aborted', 'The upload was aborted.'));
          }
        };

        xhr.send(form);
      }),
  );
}
