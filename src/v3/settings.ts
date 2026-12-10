import type { LogLevel } from '../logger';
import { setLogLevel } from '../logger';
import { JsonAdapterError } from './error';
import type { JsonAdapterHeaders, JsonAdapterOptions } from './types';

/**
 * The script-directory detection only trusts document.currentScript, which
 * the browser sets while a classic (IIFE) script runs. In ESM/CJS bundles
 * it is null and the only <script> tags belong to the app, not the adapter,
 * so silently calling them (or the /common/adapter default) is exactly
 * what the v3 API must not do.
 */
function detectedDirectory(): string | undefined {
  if (typeof document === 'undefined' || !document.currentScript) {
    return undefined;
  }
  const src = (document.currentScript as HTMLScriptElement).src || '';
  const slash = src.lastIndexOf('/');
  return slash === -1 ? undefined : src.substring(0, slash);
}

/**
 * uploadEndpointFor derives the upload endpoint from the query endpoint by
 * keeping its extension: json_adapter.php -> upload.php, json_adapter.jsp ->
 * upload.jsp, json_adapter.asp -> upload.asp and /json_adapter -> /upload
 * (the .NET routes). A deployment whose routes do not follow that shape sets
 * uploadEndpoint explicitly.
 */
function uploadEndpointFor(endpoint: string): string {
  const slash = endpoint.lastIndexOf('/');
  const directory = slash === -1 ? '' : endpoint.substring(0, slash + 1);
  const file = endpoint.substring(slash + 1);
  const dot = file.lastIndexOf('.');
  const extension = dot > 0 ? file.substring(dot) : '';
  return directory + 'upload' + extension;
}

interface Settings {
  endpoint?: string;
  uploadEndpoint?: string;
  headers?: JsonAdapterHeaders;
  credentials?: RequestInit['credentials'];
  timeout?: number;
  logLevel?: LogLevel;
  fetch?: typeof fetch;
}

const detected = detectedDirectory();

const settings: Settings = {
  endpoint: detected ? detected + '/json_adapter.php' : undefined,
  credentials: 'same-origin',
};

/**
 * configure merges options into the current settings and returns them.
 * Repeated calls keep everything that was not passed again.
 */
export function configure(options?: JsonAdapterOptions): JsonAdapterOptions {
  const next = options || {};

  if (next.endpoint !== undefined) {
    settings.endpoint = next.endpoint;
  }
  if (next.uploadEndpoint !== undefined) {
    settings.uploadEndpoint = next.uploadEndpoint;
  }
  if (next.headers !== undefined) {
    settings.headers = next.headers;
  }
  if (next.credentials !== undefined) {
    settings.credentials = next.credentials;
  }
  if (next.timeout !== undefined) {
    settings.timeout = next.timeout;
  }
  if (next.logLevel !== undefined) {
    settings.logLevel = setLogLevel(next.logLevel);
  }
  if (next.fetch !== undefined) {
    settings.fetch = next.fetch;
  }
  return getSettings();
}

/** getSettings returns a copy of the current settings. */
export function getSettings(): JsonAdapterOptions {
  return {
    endpoint: settings.endpoint,
    uploadEndpoint: resolvedUploadEndpoint(),
    headers: settings.headers,
    credentials: settings.credentials,
    timeout: settings.timeout,
    logLevel: settings.logLevel,
    fetch: settings.fetch,
  };
}

function resolvedUploadEndpoint(): string | undefined {
  if (settings.uploadEndpoint) {
    return settings.uploadEndpoint;
  }
  if (settings.endpoint) {
    return uploadEndpointFor(settings.endpoint);
  }
  return detected ? detected + '/upload.php' : undefined;
}

function missingEndpoint(kind: 'query' | 'upload'): JsonAdapterError {
  return new JsonAdapterError(
    'JsonAdapter: no ' +
      kind +
      ' endpoint configured. Call db.configure({ endpoint }) first: in ESM/CJS bundles the script directory cannot be detected.',
    {
      status: 0,
      code: 'config_error',
      title: 'Endpoint not configured',
    },
  );
}

/** queryEndpoint returns the configured query endpoint or throws. */
export function queryEndpoint(): string {
  const endpoint = settings.endpoint;
  if (!endpoint) {
    throw missingEndpoint('query');
  }
  return endpoint;
}

/** uploadEndpoint returns the configured upload endpoint or throws. */
export function uploadEndpoint(): string {
  const endpoint = resolvedUploadEndpoint();
  if (!endpoint) {
    throw missingEndpoint('upload');
  }
  return endpoint;
}

/**
 * resolveHeaders flattens the configured headers (object or function) for
 * one request.
 */
export async function resolveHeaders(): Promise<Record<string, string>> {
  const headers = settings.headers;
  if (!headers) {
    return {};
  }
  const resolved = typeof headers === 'function' ? await headers() : headers;
  const result: Record<string, string> = {};
  for (const key of Object.keys(resolved || {})) {
    result[key] = String((resolved as Record<string, unknown>)[key]);
  }
  return result;
}

/** the fetch implementation to use: configured one or the global. */
export function fetchImpl(): typeof fetch {
  return settings.fetch || fetch;
}

/** the credentials mode for every request. */
export function credentialsMode(): RequestInit['credentials'] {
  return settings.credentials || 'same-origin';
}

/** the configured default timeout in ms, if any. */
export function defaultTimeout(): number | undefined {
  return settings.timeout;
}
