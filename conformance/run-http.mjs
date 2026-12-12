#!/usr/bin/env node
// Shared protocol v3 conformance runner against a deployed adapter.
//
// Plain Node (no dependencies): reads conformance/fixture.json and
// conformance/cases/*.json, resets the database once before every case
// through the reset hook below (the repeat/after steps observe the state
// the request step left, exactly as in the in-process harnesses), sends each
// case request to
// a deployed adapter, and compares status, named headers and JSON body
// exactly — except for the volatile-value matchers
// ({"$matcher":"anyOf",...} and {"$matcher":"problem",...}), of which only
// anyOf remains in use (rolled-back insert ids); problem is still understood
// but no case uses it.
//
// Usage:
//   node conformance/run-http.mjs <base-url> [--reset <reset-url-or-command>]
//
//   <base-url>       e.g. http://localhost:8080/json_adapter.php
//                    http://localhost:8080/json_adapter
//                    http://localhost/json_adapter.asp
//                    Upload cases (an "upload" block in the case file) go to
//                    the upload endpoint derived from this URL: the file
//                    name's "json_adapter" part becomes "upload" and any
//                    query string is dropped, e.g. json_adapter.php ->
//                    upload.php, json_adapter -> upload,
//                    json_adapter.asp -> upload.asp.
//   --reset <url>    an HTTP endpoint that reseeds the database (any method;
//                    a GET with no body is sent). It must run the fixture's
//                    schema file for the deployed database's dialect
//                    (conformance/test/*.sql) and answer 2xx.
//   --reset <cmd>    or a shell command that reseeds, e.g.
//                    "sqlite3 /srv/app.db < conformance/test/conformance-schema.sql"
//                    (run through the shell; split on the first space after
//                    the command name is NOT done — the whole value is the
//                    command). Prefer the URL form when available.
//
// Upload cases write real files into the deployed adapter's configured
// upload folders (fixture.json "uploads": per folder, a directory and a
// public url prefix). The reset hook must therefore also clear those
// folders: the per-folder directories named by the deployed config, e.g.
// clearing /srv/storage/uploads/images and /srv/storage/uploads/doc for a
// PHP deployment, the ASP config's folder dirs on IIS, and so on. An upload
// case's stored file is a server-generated name returned in the response
// (matched by the generatedFileName/generatedUrl matchers); the reset
// clearing the folders is what keeps runs isolated.
//
// Keyset-walk cases (contract B.6) carry `steps`/`expect_steps`: each step
// replays the previous response's page.next as its `after` (GET query or
// body-read/batch-read entry), so the harness mints no cursor itself — it
// only carries the adapter's own. The `keysetCursor` matcher decodes a
// minted cursor and checks its values.
//
// Exit code is non-zero when any case fails; failures report the case file
// name. See conformance/README.md for deploying the fixture per adapter
// (including Classic ASP on IIS) and for the reset contract.

import { execFileSync } from 'node:child_process';
import { readdirSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
JSON.parse(readFileSync(join(here, 'fixture.json'), 'utf8'));

const args = process.argv.slice(2);
const baseUrlArg = args[0];
const resetIndex = args.indexOf('--reset');
const resetArg = resetIndex >= 0 ? args[resetIndex + 1] : null;
const seedUploadsIndex = args.indexOf('--seed-uploads');
const seedUploadsArg =
  seedUploadsIndex >= 0 ? args[seedUploadsIndex + 1] : null;
if (
  !baseUrlArg ||
  (resetIndex >= 0 && !resetArg) ||
  (seedUploadsIndex >= 0 && !seedUploadsArg)
) {
  console.error(
    'usage: node conformance/run-http.mjs <base-url> [--reset <reset-url-or-command>] [--seed-uploads <url>]',
  );
  process.exit(2);
}

function resetDatabase() {
  if (!resetArg) return;
  if (/^https?:\/\//i.test(resetArg)) {
    return fetch(resetArg, { method: 'GET' }).then(async (res) => {
      if (!res.ok) throw new Error(`reset ${resetArg} answered ${res.status}`);
    });
  }
  execFileSync(resetArg, { shell: true, stdio: 'inherit' });
  return Promise.resolve();
}

// Seeds one case's tracking rows/files (contract B.9: `seed_uploads` /
// `seed_files`, the same fields the in-process harnesses insert directly)
// through the deployment's seed endpoint: a POST of
// { uploads: [...], files: [...] } JSON to --seed-uploads, which must
// insert the rows into the tracking table (created_at defaulting to now
// when a row omits it) and create the files in the upload folders. The
// reset hook already recreated the empty tables, so seeding after it is
// enough; cases without seed data send nothing.
async function seedCaseUploads(kase) {
  const uploads = kase.seed_uploads ?? [];
  const files = kase.seed_files ?? [];
  if (uploads.length === 0 && files.length === 0) return;
  if (!seedUploadsArg) {
    throw new Error(
      'case carries seed_uploads/seed_files but no --seed-uploads endpoint was given',
    );
  }
  const res = await fetch(seedUploadsArg, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ uploads, files }),
  });
  if (!res.ok) {
    throw new Error(`seed-uploads ${seedUploadsArg} answered ${res.status}`);
  }
}

function uploadUrl() {
  const url = new URL(baseUrlArg);
  url.search = '';
  url.hash = '';
  url.pathname = url.pathname.replace(/json_adapter(\.[^/]*)?$/, 'upload$1');
  return url;
}

function uploadFileBytes(file) {
  if (!file) return null;
  if (file.fixture) {
    const name = file.fixture.split(/[\\/]/).pop();
    return readFileSync(join(here, 'files', name));
  }
  return Buffer.from(file.bytes_base64 ?? '', 'base64');
}

function isUploadRequest(request) {
  if (request.upload) return true;
  const method = (request.method ?? 'GET').toUpperCase();
  if (method !== 'POST' || !request.body || typeof request.body !== 'object') {
    return false;
  }
  // A body read or batch read (contract B.2.5/B.2.6) is a query request even
  // when an entry happens to carry folder/type-shaped keys.
  if ('read' in request.body || 'reads' in request.body) return false;
  const contentType = Object.entries(request.headers ?? {}).find(
    ([key]) => key.toLowerCase() === 'content-type',
  )?.[1];
  if (!contentType || /multipart\/form-data/i.test(contentType)) return false;
  return 'folder' in request.body || 'type' in request.body;
}

function buildUrl(request) {
  const url = new URL(baseUrlArg);
  for (const [key, value] of Object.entries(request.query ?? {})) {
    const text =
      key === 'params' || key === 'filter'
        ? JSON.stringify(value)
        : typeof value === 'boolean'
          ? value
            ? 'true'
            : 'false'
          : value === null
            ? ''
            : String(value);
    url.searchParams.set(key, text);
  }
  return url;
}

// Generated upload paths captured from earlier steps of the current case,
// by "<folder>|<extension>" (contract B.9). Reset before every case.
let GENERATED_PATHS = new Map();

function resetGeneratedPaths() {
  GENERATED_PATHS = new Map();
}

function substituteGenerated(node) {
  if (Array.isArray(node)) return node.map(substituteGenerated);
  if (node && typeof node === 'object') {
    const out = {};
    for (const [key, value] of Object.entries(node)) {
      out[key] = substituteGenerated(value);
    }
    return out;
  }
  if (typeof node === 'string' && node.includes('$GENERATED_')) {
    // The token may be embedded ("doc/$GENERATED_DOC_TXT"): replace it with
    // the captured path's file name.
    return node.replace(
      /\$GENERATED_([A-Za-z0-9]+)_([A-Za-z0-9]+)/g,
      (_m, folder, ext) => {
        const captured = GENERATED_PATHS.get(
          `${folder.toLowerCase()}|${ext.toLowerCase()}`,
        );
        if (!captured) return _m;
        const slash = captured.lastIndexOf('/');
        return slash < 0 ? captured : captured.slice(slash + 1);
      },
    );
  }
  return node;
}

function matches(expected, actual) {
  if (
    expected &&
    typeof expected === 'object' &&
    !Array.isArray(expected) &&
    '$matcher' in expected
  ) {
    if (expected.$matcher === 'anyOf')
      return (expected.of ?? []).some((o) => matches(o, actual));
    if (expected.$matcher === 'generatedUploadPath') {
      if (typeof actual !== 'string') return false;
      const folder = expected.folder ?? '';
      const extension = expected.extension ?? '';
      const captured = GENERATED_PATHS.get(
        `${folder.toLowerCase()}|${extension.toLowerCase()}`,
      );
      if (captured) return actual === captured;
      // Before any capture (a body that IS the upload response) the shape
      // alone proves the matcher: <folder>/<hex>.<ext>.
      const prefix = `${folder}/`;
      if (!actual.startsWith(prefix)) return false;
      const tail = actual.slice(prefix.length);
      const dot = tail.lastIndexOf('.');
      return (
        dot > 0 &&
        /^[0-9a-f]{8,}$/.test(tail.slice(0, dot)) &&
        tail.slice(dot + 1) === extension
      );
    }
    if (expected.$matcher === 'falsy') {
      // claimed is an integer-like 0/1 column on every database
      // (contract B.9.1); only falsiness is checked.
      return actual === 0 || actual === false || actual === '0';
    }
    if (expected.$matcher === 'truthy') {
      // claimed is an integer-like 0/1 column on every database
      // (contract B.9.1); only truthiness is checked.
      return actual === 1 || actual === true || actual === '1';
    }
    if (expected.$matcher === 'anyTimestamp') {
      // created_at is adapter-written "now" text (or a driver timestamp);
      // only its presence is checked.
      return (
        (typeof actual === 'string' && actual !== '') ||
        typeof actual === 'number'
      );
    }
    if (expected.$matcher === 'generatedFileName') {
      if (typeof actual !== 'string') return false;
      const extension = expected.extension ?? '';
      // A plain generated name only: a hex stem (adapters differ in its
      // length), one dot, the validated extension — no separator or dot
      // segment survives (B.9).
      return new RegExp(
        `^[0-9a-f]{8,}\\.${extension.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}$`,
      ).test(actual);
    }
    if (expected.$matcher === 'generatedUrl') {
      if (typeof actual !== 'string') return false;
      const prefix = expected.prefix ?? '';
      if (!actual.startsWith(prefix)) return false;
      const tail = actual.slice(prefix.length);
      const dot = tail.lastIndexOf('.');
      return (
        dot > 0 &&
        /^[0-9a-f]{8,}$/.test(tail.slice(0, dot)) &&
        /^[A-Za-z0-9]+$/.test(tail.slice(dot + 1))
      );
    }
    if (expected.$matcher === 'keysetCursor') {
      // The minted cursor must decode to exactly the expected values:
      // base64url of {v: 1, values: [...]} (contract B.6).
      if (typeof actual !== 'string' || !/^[A-Za-z0-9_-]+$/.test(actual))
        return false;
      let decoded;
      try {
        decoded = JSON.parse(Buffer.from(actual, 'base64url').toString('utf8'));
      } catch {
        return false;
      }
      return (
        !!decoded &&
        typeof decoded === 'object' &&
        !Array.isArray(decoded) &&
        Object.keys(decoded).length === 2 &&
        decoded.v === 1 &&
        matches(expected.values ?? [], decoded.values)
      );
    }
    if (expected.$matcher === 'problem') {
      return (
        !!actual &&
        actual.type === 'about:blank' &&
        actual.status === expected.status &&
        actual.code === expected.code &&
        (expected.title === undefined ||
          matches(expected.title, actual.title)) &&
        !('detail' in actual)
      );
    }
    return false;
  }
  if (Array.isArray(expected)) {
    return (
      Array.isArray(actual) &&
      actual.length === expected.length &&
      expected.every((item, i) => matches(item, actual[i]))
    );
  }
  if (expected && typeof expected === 'object') {
    if (!actual || typeof actual !== 'object' || Array.isArray(actual))
      return false;
    const expectedKeys = Object.keys(expected).sort();
    const actualKeys = Object.keys(actual).sort();
    if (expectedKeys.join() !== actualKeys.join()) return false;
    return expectedKeys.every((key) => matches(expected[key], actual[key]));
  }
  if (typeof expected === 'string' && typeof actual === 'number')
    return Number(expected) === actual;
  if (typeof expected === 'number' && typeof actual === 'string')
    return expected === Number(actual);
  return expected === actual;
}

function findKeysetCursor(body) {
  if (body && typeof body === 'object' && !Array.isArray(body)) {
    const next = body.page?.next;
    if (typeof next === 'string') return next;
    // A batch-read entry's minted cursor rides one level down.
    if (Array.isArray(body.results)) {
      for (const entry of body.results) {
        const found = findKeysetCursor(entry?.body);
        if (found) return found;
      }
    }
  }
  return null;
}

function keysetStepRequest(step, cursor) {
  const request = structuredClone(step);
  if (cursor === null) return request;
  if (request.body?.read && typeof request.body.read === 'object') {
    request.body.read.after = cursor;
  } else if (
    Array.isArray(request.body?.reads) &&
    request.body.reads.length > 0
  ) {
    // The keyset entry is the one declaring `after`.
    for (const entry of request.body.reads) {
      if (entry && typeof entry === 'object' && 'after' in entry) {
        entry.after = cursor;
      }
    }
  } else {
    request.query = { ...(request.query ?? {}), after: cursor };
  }
  return request;
}

async function runStep(_kase, request, expect, label, fileName) {
  const headers = { ...(request.headers ?? {}) };
  let body;
  let url = buildUrl(request);
  if (isUploadRequest(request)) {
    url = uploadUrl();
    if (request.upload) {
      const form = new FormData();
      for (const [name, value] of Object.entries(request.upload.fields ?? {})) {
        form.append(name, String(value));
      }
      if (request.upload.file) {
        const file = request.upload.file;
        const bytes = uploadFileBytes(file);
        const blob = new Blob([bytes], {
          type: file.content_type ?? 'application/octet-stream',
        });
        form.append('file', blob, file.name ?? '');
      }
      body = form;
      for (const name of Object.keys(headers)) {
        if (name.toLowerCase() === 'content-type') delete headers[name];
      }
    } else if (request.body !== undefined) {
      body =
        typeof request.body === 'string'
          ? request.body
          : JSON.stringify(request.body);
      if (
        !Object.keys(headers).some((k) => k.toLowerCase() === 'content-type')
      ) {
        headers['Content-Type'] = 'application/json; charset=utf-8';
      }
    }
  } else if (request.body !== undefined) {
    body =
      typeof request.body === 'string'
        ? request.body
        : JSON.stringify(request.body);
    if (!Object.keys(headers).some((k) => k.toLowerCase() === 'content-type')) {
      headers['Content-Type'] = 'application/json; charset=utf-8';
    }
  }
  const response = await fetch(url, {
    method: request.method ?? 'GET',
    headers,
    body,
  });
  const text = await response.text();
  let actual;
  try {
    actual = JSON.parse(text);
  } catch {
    actual = text;
  }
  // Remember every generated upload path this case produced, by folder and
  // extension, so a later step can name it (contract B.9).
  if (
    actual &&
    typeof actual === 'object' &&
    typeof actual.path === 'string' &&
    typeof actual.folder === 'string' &&
    typeof actual.file === 'string'
  ) {
    const dot = actual.file.lastIndexOf('.');
    if (dot > 0) {
      GENERATED_PATHS.set(
        `${actual.folder.toLowerCase()}|${actual.file.slice(dot + 1).toLowerCase()}`,
        actual.path,
      );
    }
  }
  const failures = [];
  if (response.status !== expect.status) {
    failures.push(
      `status ${response.status}, expected ${expect.status}; body ${text.slice(0, 400)}`,
    );
  } else {
    for (const [name, value] of Object.entries(expect.headers ?? {})) {
      const actualHeader = response.headers.get(name);
      if (
        value &&
        typeof value === 'object' &&
        value.$matcher === 'requestId'
      ) {
        // The generated request id (contract B.8): present and matching
        // the documented shape, never an exact value.
        if (!actualHeader || !/^[A-Za-z0-9._-]{1,64}$/.test(actualHeader))
          failures.push(
            `header ${name} '${actualHeader}', expected a generated request id`,
          );
        continue;
      }
      if (actualHeader !== value)
        failures.push(`header ${name} '${actualHeader}', expected '${value}'`);
    }
    if (!matches(substituteGenerated(expect.body), actual)) {
      failures.push(
        `body ${JSON.stringify(actual)}, expected ${JSON.stringify(expect.body)}`,
      );
    }
  }
  return {
    failures: failures.map((f) => `${fileName} (${label}): ${f}`),
    cursor: findKeysetCursor(actual),
  };
}

const casesDir = join(here, 'cases');
const files = readdirSync(casesDir)
  .filter((f) => f.endsWith('.json'))
  .sort();
let failures = [];
for (const file of files) {
  const kase = JSON.parse(readFileSync(join(casesDir, file), 'utf8'));
  // One reset per case, before its first step -- exactly like the
  // in-process harnesses. The repeat/after steps then observe the state
  // the request step left (idempotency keys, batch commits/rollbacks);
  // resetting between steps would erase what those steps exist to prove.
  await resetDatabase();
  await seedCaseUploads(kase);
  resetGeneratedPaths();
  const first = await runStep(kase, kase.request, kase.expect, 'request', file);
  failures = failures.concat(first.failures);
  let cursor = first.cursor;
  if (kase.steps) {
    for (const [index, step] of kase.steps.entries()) {
      const stepped = await runStep(
        kase,
        keysetStepRequest(step, cursor),
        kase.expect_steps?.[index],
        `step ${index}`,
        file,
      );
      failures = failures.concat(stepped.failures);
      if (stepped.cursor) cursor = stepped.cursor;
    }
  }
  if (kase.repeat) {
    const repeated = await runStep(
      kase,
      kase.repeat,
      kase.expect_repeat,
      'repeat',
      file,
    );
    failures = failures.concat(repeated.failures);
    if (repeated.cursor) cursor = repeated.cursor;
  }
  if (kase.after)
    failures = failures.concat(
      (await runStep(kase, kase.after, kase.expect_after, 'after', file))
        .failures,
    );
}

if (failures.length > 0) {
  console.error(failures.join('\n'));
  console.error(`\n${failures.length} failure(s) across ${files.length} cases`);
  process.exit(1);
}
console.log(`conformance: ${files.length} cases passed against ${baseUrlArg}`);
