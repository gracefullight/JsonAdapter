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
if (!baseUrlArg || (resetIndex >= 0 && !resetArg)) {
  console.error(
    'usage: node conformance/run-http.mjs <base-url> [--reset <reset-url-or-command>]',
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

function matches(expected, actual) {
  if (
    expected &&
    typeof expected === 'object' &&
    !Array.isArray(expected) &&
    '$matcher' in expected
  ) {
    if (expected.$matcher === 'anyOf')
      return (expected.of ?? []).some((o) => matches(o, actual));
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

async function runStep(_kase, request, expect, label, fileName) {
  const headers = { ...(request.headers ?? {}) };
  let body;
  if (request.body !== undefined) {
    body =
      typeof request.body === 'string'
        ? request.body
        : JSON.stringify(request.body);
    if (!Object.keys(headers).some((k) => k.toLowerCase() === 'content-type')) {
      headers['Content-Type'] = 'application/json; charset=utf-8';
    }
  }
  const response = await fetch(buildUrl(request), {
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
  const failures = [];
  if (response.status !== expect.status) {
    failures.push(
      `status ${response.status}, expected ${expect.status}; body ${text.slice(0, 400)}`,
    );
  } else {
    for (const [name, value] of Object.entries(expect.headers ?? {})) {
      const actualHeader = response.headers.get(name);
      if (actualHeader !== value)
        failures.push(`header ${name} '${actualHeader}', expected '${value}'`);
    }
    if (!matches(expect.body, actual)) {
      failures.push(
        `body ${JSON.stringify(actual)}, expected ${JSON.stringify(expect.body)}`,
      );
    }
  }
  return failures.map((f) => `${fileName} (${label}): ${f}`);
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
  failures = failures.concat(
    await runStep(kase, kase.request, kase.expect, 'request', file),
  );
  if (kase.repeat)
    failures = failures.concat(
      await runStep(kase, kase.repeat, kase.expect_repeat, 'repeat', file),
    );
  if (kase.after)
    failures = failures.concat(
      await runStep(kase, kase.after, kase.expect_after, 'after', file),
    );
}

if (failures.length > 0) {
  console.error(failures.join('\n'));
  console.error(`\n${failures.length} failure(s) across ${files.length} cases`);
  process.exit(1);
}
console.log(`conformance: ${files.length} cases passed against ${baseUrlArg}`);
