/**
 * Simulated protocol v3 backend for the demo site.
 *
 * This module is NOT part of the library: it is only bundled into the demo
 * site (and imported by the site example tests). It answers the v3 requests
 * the real client (`src/`) sends, for a handful of named queries over an
 * in-memory dataset, following docs/backend-contract.md Part B: read
 * success/problem shapes, filters, page and keyset paging, writes with
 * insertId, batch writes with rollback, batch reads, reads in the request
 * body, an Idempotency-Key replay, and upload refusals. There is no real
 * database behind it, and the site says so on every page.
 *
 * The fetch function matches the client's custom-fetch seam
 * (`db.configure({ fetch })`): it receives the same (url, init) the client
 * would pass to the global fetch, records every exchange for display, and
 * resolves with a minimal Response-shaped object (ok/status/headers/json).
 */

export interface SimulatedRequest {
  method: string;
  url: string;
  headers: Record<string, string>;
  bodyText: string;
}

export interface SimulatedResponseRecord {
  status: number;
  headers: Record<string, string>;
  bodyText: string;
}

export interface SimulatedExchange {
  request: SimulatedRequest;
  response: SimulatedResponseRecord;
}

export interface SimulatedBackend {
  fetch: typeof fetch;
  reset: () => void;
  exchanges: SimulatedExchange[];
}

interface UserRow {
  id: number;
  name: string;
  age: number;
  status: string;
  created_at: string;
}

interface OrderRow {
  id: number;
  customer: string;
  total: number;
}

interface LineRow {
  id: number;
  order_id: number;
  sku: string;
  qty: number;
}

type Row = UserRow | OrderRow | LineRow;
type Params = Record<string, unknown>;

interface State {
  users: UserRow[];
  orders: OrderRow[];
  lines: LineRow[];
  /** uploaded path -> claimed? (upload tracking, simulated as configured) */
  uploads: Map<string, boolean>;
  uploadSeq: number;
}

interface WriteResult {
  affected: number;
  insertId?: number;
}

interface KeysetColumn {
  column: string;
  order: 'asc' | 'desc';
}

interface QueryDef {
  kind: 'read' | 'write';
  params: string[];
  filters?: string[];
  keyset?: KeysetColumn[];
  readRows?: (state: State, params: Params) => Row[];
  writeRun?: (state: State, params: Params) => WriteResult;
}

const TITLES: Record<string, string> = {
  bad_request: 'Bad request',
  unauthenticated: 'Unauthenticated',
  forbidden: 'Forbidden',
  unknown_query: 'Unknown query',
  wrong_method: 'Wrong method',
  batch_failed: 'Batch failed',
  idempotency_mismatch: 'Idempotency mismatch',
  idempotency_in_progress: 'Idempotency in progress',
  upload_unclaimed: 'Upload not claimable',
  too_large: 'Upload too large',
  unsupported_type: 'Unsupported type',
  server_error: 'Server error',
  timeout: 'Query timeout',
};

const STATUS_TEXT: Record<number, string> = {
  200: 'OK',
  201: 'Created',
  400: 'Bad Request',
  401: 'Unauthorized',
  403: 'Forbidden',
  404: 'Not Found',
  405: 'Method Not Allowed',
  409: 'Conflict',
  413: 'Content Too Large',
  415: 'Unsupported Media Type',
  500: 'Internal Server Error',
  504: 'Gateway Timeout',
};

const FILTER_OPS = [
  'eq',
  'ne',
  'lt',
  'lte',
  'gt',
  'ge',
  'in',
  'notin',
  'between',
  'like',
];

const USER_FILTER_COLUMNS = ['id', 'name', 'age', 'status', 'created_at'];
const KEYSET_COLUMNS: KeysetColumn[] = [
  { column: 'created_at', order: 'desc' },
  { column: 'id', order: 'desc' },
];

const DEFAULT_SIZE = 20;
const MAX_SIZE = 100;
const MAX_PAGE = 10000;

class SimProblem extends Error {
  readonly status: number;
  readonly code: string;
  step?: number;

  constructor(status: number, code: string, step?: number) {
    super(code);
    this.status = status;
    this.code = code;
    this.step = step;
  }
}

function badRequest(step?: number): SimProblem {
  return new SimProblem(400, 'bad_request', step);
}

function problemBody(problem: SimProblem): Record<string, unknown> {
  const body: Record<string, unknown> = {
    type: 'about:blank',
    title: TITLES[problem.code] || 'Error',
    status: problem.status,
    code: problem.code,
  };
  if (problem.step !== undefined) {
    body.step = problem.step;
  }
  return body;
}

function seedUsers(): UserRow[] {
  const rows: Array<[string, number, string]> = [
    ['Ada', 36, 'active'],
    ['Grace', 33, 'active'],
    ['Linus', 54, 'active'],
    ['Margaret', 45, 'inactive'],
    ['Alan', 41, 'active'],
    ['Edsger', 34, 'inactive'],
    ['Barbara', 28, 'active'],
    ['Donald', 31, 'active'],
    ['Radia', 29, 'inactive'],
    ['Ken', 26, 'active'],
    ['Bjarne', 39, 'active'],
    ['Adele', 52, 'active'],
  ];
  return rows.map(([name, age, status], index) => ({
    id: index + 1,
    name,
    age,
    status,
    created_at: '2024-01-' + String(index + 1).padStart(2, '0'),
  }));
}

function nextId(rows: Array<{ id: number }>): number {
  return rows.reduce((max, row) => Math.max(max, row.id), 0) + 1;
}

function isScalar(value: unknown): boolean {
  return (
    value === null ||
    typeof value === 'string' ||
    typeof value === 'number' ||
    typeof value === 'boolean'
  );
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function validateParams(def: QueryDef, params: Params): void {
  for (const key of Object.keys(params)) {
    if (!def.params.includes(key)) {
      throw badRequest();
    }
    if (!isScalar(params[key])) {
      throw badRequest();
    }
  }
  for (const required of def.params) {
    if (!(required in params)) {
      throw badRequest();
    }
  }
}

function compareValues(a: unknown, b: unknown): number {
  if (typeof a === 'number' && typeof b === 'number') {
    return a - b;
  }
  const aNumber = Number(a);
  const bNumber = Number(b);
  if (
    a !== '' &&
    b !== '' &&
    a !== null &&
    b !== null &&
    !Number.isNaN(aNumber) &&
    !Number.isNaN(bNumber)
  ) {
    return aNumber - bNumber;
  }
  const aString = String(a);
  const bString = String(b);
  if (aString < bString) {
    return -1;
  }
  if (aString > bString) {
    return 1;
  }
  return 0;
}

function valuesEqual(a: unknown, b: unknown): boolean {
  return compareValues(a, b) === 0 && String(a) === String(b);
}

function likeMatches(value: string, pattern: string): boolean {
  const source = pattern
    .split('%')
    .map((part) => part.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'))
    .join('.*');
  return new RegExp('^' + source + '$', 's').test(value);
}

function applyFilters(
  rows: Row[],
  filters: unknown,
  allowlist: string[] | undefined,
): Row[] {
  if (filters === undefined) {
    return rows;
  }
  if (!Array.isArray(filters)) {
    throw badRequest();
  }
  if (filters.length > 0 && !allowlist) {
    throw badRequest();
  }
  let result = rows;
  for (const filter of filters) {
    if (!isPlainObject(filter)) {
      throw badRequest();
    }
    const column = filter.column;
    const op = filter.op;
    const value = filter.value;
    if (typeof column !== 'string' || !allowlist?.includes(column)) {
      throw badRequest();
    }
    if (typeof op !== 'string' || !FILTER_OPS.includes(op)) {
      throw badRequest();
    }
    if (op === 'in' || op === 'notin') {
      if (
        !Array.isArray(value) ||
        value.length === 0 ||
        !value.every(isScalar)
      ) {
        throw badRequest();
      }
    } else if (op === 'between') {
      if (
        !Array.isArray(value) ||
        value.length !== 2 ||
        !value.every(isScalar)
      ) {
        throw badRequest();
      }
    } else if (op === 'like') {
      if (typeof value !== 'string') {
        throw badRequest();
      }
    } else if (!isScalar(value)) {
      throw badRequest();
    }
    result = result.filter((row) => {
      const cell = (row as Record<string, unknown>)[column];
      switch (op) {
        case 'eq':
          return valuesEqual(cell, value);
        case 'ne':
          return !valuesEqual(cell, value);
        case 'lt':
          return compareValues(cell, value) < 0;
        case 'lte':
          return compareValues(cell, value) <= 0;
        case 'gt':
          return compareValues(cell, value) > 0;
        case 'ge':
          return compareValues(cell, value) >= 0;
        case 'in':
          return (value as unknown[]).some((item) => valuesEqual(cell, item));
        case 'notin':
          return !(value as unknown[]).some((item) =>
            valuesEqual(cell, item),
          );
        case 'between': {
          const pair = value as unknown[];
          return (
            compareValues(cell, pair[0]) >= 0 &&
            compareValues(cell, pair[1]) <= 0
          );
        }
        case 'like':
          return likeMatches(String(cell), value as string);
        default:
          return false;
      }
    });
  }
  return result;
}

function parseIntegerField(value: unknown, fromBody: boolean): number {
  if (typeof value === 'number') {
    if (!Number.isInteger(value)) {
      throw badRequest();
    }
    return value;
  }
  // GET values arrive as strings; body reads must carry real JSON types
  // and a string there is refused, never coerced (contract B.2.5).
  if (!fromBody && typeof value === 'string' && /^-?\d+$/.test(value)) {
    return Number(value);
  }
  throw badRequest();
}

function parseSize(value: unknown, fromBody: boolean): number {
  if (value === undefined) {
    return DEFAULT_SIZE;
  }
  const size = parseIntegerField(value, fromBody);
  if (size < 1) {
    throw badRequest();
  }
  return Math.min(size, MAX_SIZE);
}

function pageBody(
  rows: Row[],
  pageValue: unknown,
  sizeValue: unknown,
  totalValue: unknown,
  fromBody: boolean,
): Record<string, unknown> {
  const page = parseIntegerField(pageValue, fromBody);
  if (page < 1) {
    throw badRequest();
  }
  const appliedPage = Math.min(page, MAX_PAGE);
  const size = parseSize(sizeValue, fromBody);
  // `total`: on GET the literal strings "true"/"false" (case-insensitive);
  // in a body read a real JSON boolean — never coerced from strings.
  let withTotal: boolean;
  if (totalValue === undefined) {
    withTotal = true;
  } else if (fromBody) {
    if (typeof totalValue !== 'boolean') {
      throw badRequest();
    }
    withTotal = totalValue;
  } else if (
    typeof totalValue === 'string' &&
    totalValue.toLowerCase() === 'true'
  ) {
    withTotal = true;
  } else if (
    typeof totalValue === 'string' &&
    totalValue.toLowerCase() === 'false'
  ) {
    withTotal = false;
  } else {
    throw badRequest();
  }
  const start = (appliedPage - 1) * size;
  if (withTotal) {
    return {
      data: rows.slice(start, start + size),
      page: { page: appliedPage, size, total: rows.length },
    };
  }
  const fetched = rows.slice(start, start + size + 1);
  const hasMore = fetched.length > size;
  return {
    data: fetched.slice(0, size),
    page: { page: appliedPage, size, hasMore },
  };
}

function encodeCursor(values: unknown[]): string {
  const json = JSON.stringify({ v: 1, values });
  return btoa(json).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function decodeCursor(cursor: string, arity: number): unknown[] {
  let parsed: unknown;
  try {
    const base64 = cursor.replace(/-/g, '+').replace(/_/g, '/');
    const padded = base64 + '='.repeat((4 - (base64.length % 4)) % 4);
    parsed = JSON.parse(atob(padded));
  } catch {
    throw badRequest();
  }
  if (
    !isPlainObject(parsed) ||
    parsed.v !== 1 ||
    !Array.isArray(parsed.values) ||
    parsed.values.length !== arity ||
    !parsed.values.every(
      (value) =>
        typeof value === 'string' ||
        typeof value === 'number' ||
        typeof value === 'boolean',
    )
  ) {
    throw badRequest();
  }
  return parsed.values;
}

function keysetBody(
  rows: Row[],
  keyset: KeysetColumn[],
  afterValue: unknown,
  sizeValue: unknown,
  fromBody: boolean,
): Record<string, unknown> {
  if (afterValue !== null && typeof afterValue !== 'string') {
    throw badRequest();
  }
  const size = parseSize(sizeValue, fromBody);
  const sorted = [...rows].sort((a, b) => {
    for (const { column, order } of keyset) {
      const cmp = compareValues(
        (a as Record<string, unknown>)[column],
        (b as Record<string, unknown>)[column],
      );
      if (cmp !== 0) {
        return order === 'desc' ? -cmp : cmp;
      }
    }
    return 0;
  });
  let remaining = sorted;
  if (typeof afterValue === 'string' && afterValue !== '') {
    const cursorValues = decodeCursor(afterValue, keyset.length);
    remaining = sorted.filter((row) => {
      for (let i = 0; i < keyset.length; i++) {
        const { column, order } = keyset[i];
        const cmp = compareValues(
          (row as Record<string, unknown>)[column],
          cursorValues[i],
        );
        if (cmp !== 0) {
          return order === 'desc' ? cmp < 0 : cmp > 0;
        }
      }
      return false;
    });
  }
  const fetched = remaining.slice(0, size + 1);
  const hasMore = fetched.length > size;
  const data = fetched.slice(0, size);
  let next: string | null = null;
  if (hasMore && data.length > 0) {
    const last = data[data.length - 1] as Record<string, unknown>;
    next = encodeCursor(keyset.map(({ column }) => last[column]));
  }
  return { data, page: { size, hasMore, next } };
}

const QUERIES: Record<string, QueryDef> = {
  getUser: {
    kind: 'read',
    params: ['id'],
    readRows: (state, params) =>
      state.users
        .filter((user) => user.id === Number(params.id))
        .map((row) => ({ ...row })),
  },
  listUsers: {
    kind: 'read',
    params: [],
    filters: USER_FILTER_COLUMNS,
    readRows: (state) =>
      [...state.users]
        .sort((a, b) => a.id - b.id)
        .map((row) => ({ ...row })),
  },
  listUsersKeyset: {
    kind: 'read',
    params: [],
    filters: USER_FILTER_COLUMNS,
    keyset: KEYSET_COLUMNS,
    readRows: (state) => state.users.map((row) => ({ ...row })),
  },
  listOrders: {
    kind: 'read',
    params: [],
    readRows: (state) =>
      [...state.orders]
        .sort((a, b) => a.id - b.id)
        .map((row) => ({ ...row })),
  },
  insertUser: {
    kind: 'write',
    params: ['name', 'age'],
    writeRun: (state, params) => {
      const id = nextId(state.users);
      state.users.push({
        id,
        name: String(params.name),
        age: Number(params.age),
        status: 'active',
        created_at: '2024-01-' + String(Math.min(id, 28)).padStart(2, '0'),
      });
      return { affected: 1, insertId: id };
    },
  },
  updateUser: {
    kind: 'write',
    params: ['id', 'name'],
    writeRun: (state, params) => {
      const row = state.users.find((user) => user.id === Number(params.id));
      if (!row) {
        return { affected: 0 };
      }
      row.name = String(params.name);
      return { affected: 1 };
    },
  },
  insertOrder: {
    kind: 'write',
    params: ['customer', 'total'],
    writeRun: (state, params) => {
      const id = nextId(state.orders);
      state.orders.push({
        id,
        customer: String(params.customer),
        total: Number(params.total),
      });
      return { affected: 1, insertId: id };
    },
  },
  insertLine: {
    kind: 'write',
    params: ['orderId', 'sku', 'qty'],
    writeRun: (state, params) => {
      const id = nextId(state.lines);
      state.lines.push({
        id,
        order_id: Number(params.orderId),
        sku: String(params.sku),
        qty: Number(params.qty),
      });
      return { affected: 1, insertId: id };
    },
  },
};

interface ReadInput {
  name: unknown;
  params: unknown;
  filter: unknown;
  page: unknown;
  size: unknown;
  total: unknown;
  after: unknown;
  hasAfter: boolean;
  /** true when the read arrived in a POST body (B.2.5/B.2.6): real JSON types, never coerced from strings */
  fromBody: boolean;
}

function handleRead(state: State, input: ReadInput): Record<string, unknown> {
  if (typeof input.name !== 'string' || input.name === '') {
    throw badRequest();
  }
  const def = QUERIES[input.name];
  if (!def) {
    throw new SimProblem(404, 'unknown_query');
  }
  if (def.kind !== 'read' || !def.readRows) {
    throw new SimProblem(405, 'wrong_method');
  }
  const params = input.params === undefined ? {} : input.params;
  if (!isPlainObject(params)) {
    throw badRequest();
  }
  validateParams(def, params);
  if (input.hasAfter && input.page !== undefined) {
    throw badRequest();
  }
  if (input.hasAfter && input.total !== undefined) {
    throw badRequest();
  }
  const rows = applyFilters(def.readRows(state, params), input.filter, def.filters);
  if (input.hasAfter) {
    if (!def.keyset) {
      throw badRequest();
    }
    return keysetBody(
      rows,
      def.keyset,
      input.after === undefined ? null : input.after,
      input.size,
      input.fromBody,
    );
  }
  if (input.page === undefined) {
    return { data: rows };
  }
  return pageBody(rows, input.page, input.size, input.total, input.fromBody);
}

function snapshot(state: State): string {
  return JSON.stringify({
    users: state.users,
    orders: state.orders,
    lines: state.lines,
    uploads: [...state.uploads.entries()],
    uploadSeq: state.uploadSeq,
  });
}

function restore(state: State, snap: string): void {
  const parsed = JSON.parse(snap) as {
    users: UserRow[];
    orders: OrderRow[];
    lines: LineRow[];
    uploads: Array<[string, boolean]>;
    uploadSeq: number;
  };
  state.users = parsed.users;
  state.orders = parsed.orders;
  state.lines = parsed.lines;
  state.uploads = new Map(parsed.uploads);
  state.uploadSeq = parsed.uploadSeq;
}

function claimUploads(state: State, uploads: unknown, snap: string): void {
  if (uploads === undefined) {
    return;
  }
  if (
    !Array.isArray(uploads) ||
    uploads.length < 1 ||
    uploads.length > 50 ||
    !uploads.every((path) => typeof path === 'string' && path !== '')
  ) {
    throw badRequest();
  }
  for (const path of uploads as string[]) {
    if (!state.uploads.has(path) || state.uploads.get(path)) {
      restore(state, snap);
      throw new SimProblem(409, 'upload_unclaimed');
    }
  }
  for (const path of uploads as string[]) {
    state.uploads.set(path, true);
  }
}

interface StepResult {
  affected: number;
  insertId?: number;
}

function runWrite(
  state: State,
  name: unknown,
  params: Params,
  snap: string,
): StepResult {
  if (typeof name !== 'string' || name === '') {
    throw badRequest();
  }
  const def = QUERIES[name];
  if (!def) {
    throw new SimProblem(404, 'unknown_query');
  }
  if (def.kind !== 'write' || !def.writeRun) {
    throw new SimProblem(405, 'wrong_method');
  }
  validateParams(def, params);
  return def.writeRun(state, params);
}

function handleBatch(
  state: State,
  batch: unknown,
  uploads: unknown,
): { results: StepResult[] } {
  if (!Array.isArray(batch) || batch.length < 1 || batch.length > 50) {
    throw badRequest();
  }
  const snap = snapshot(state);
  // Validate $insertId references before anything runs (contract B.2.3).
  batch.forEach((step, index) => {
    if (!isPlainObject(step)) {
      throw badRequest(index);
    }
    const params = step.params === undefined ? {} : step.params;
    if (!isPlainObject(params)) {
      throw badRequest(index);
    }
    // Every step must name a configured write (contract B.2.3): a read
    // query here is refused before anything runs.
    if (typeof step.name === 'string') {
      const stepDef = QUERIES[step.name];
      if (stepDef && stepDef.kind !== 'write') {
        throw badRequest(index);
      }
    }
    for (const value of Object.values(params)) {
      if (isPlainObject(value)) {
        const ref = value.$insertId;
        if (
          Object.keys(value).length !== 1 ||
          typeof ref !== 'number' ||
          !Number.isInteger(ref) ||
          ref < 0 ||
          ref >= index
        ) {
          throw badRequest(index);
        }
      }
    }
    if (
      step.expect !== undefined &&
      (!isPlainObject(step.expect) ||
        typeof step.expect.affected !== 'number' ||
        !Number.isInteger(step.expect.affected) ||
        (step.expect.affected as number) < 0)
    ) {
      throw badRequest(index);
    }
  });
  const results: StepResult[] = [];
  for (let index = 0; index < batch.length; index++) {
    const step = batch[index] as Record<string, unknown>;
    try {
      const rawParams = (step.params === undefined ? {} : step.params) as Params;
      const params: Params = {};
      for (const [key, value] of Object.entries(rawParams)) {
        if (isPlainObject(value)) {
          const ref = value.$insertId as number;
          const insertId = results[ref]?.insertId;
          if (insertId === undefined) {
            restore(state, snap);
            throw new SimProblem(409, 'batch_failed', index);
          }
          params[key] = insertId;
        } else {
          params[key] = value;
        }
      }
      const def = typeof step.name === 'string' ? QUERIES[step.name] : undefined;
      if (def && def.kind !== 'write') {
        restore(state, snap);
        throw badRequest(index);
      }
      const result = runWrite(state, step.name, params, snap);
      if (
        step.expect !== undefined &&
        (step.expect as { affected: number }).affected !== result.affected
      ) {
        restore(state, snap);
        throw new SimProblem(409, 'batch_failed', index);
      }
      results.push(result);
    } catch (error) {
      if (error instanceof SimProblem) {
        if (error.step === undefined) {
          error.step = index;
        }
        restore(state, snap);
        throw error;
      }
      restore(state, snap);
      throw new SimProblem(500, 'server_error', index);
    }
  }
  claimUploads(state, uploads, snap);
  return { results };
}

function handleReads(
  state: State,
  reads: unknown,
): { results: Array<{ status: number; body: Record<string, unknown> }> } {
  if (!Array.isArray(reads) || reads.length < 1 || reads.length > 20) {
    throw badRequest();
  }
  for (const entry of reads) {
    if (!isPlainObject(entry)) {
      throw badRequest();
    }
  }
  const results = reads.map((entry) => {
    const record = entry as Record<string, unknown>;
    try {
      const body = handleRead(state, readInputFrom(record));
      return { status: 200, body };
    } catch (error) {
      if (error instanceof SimProblem) {
        return { status: error.status, body: problemBody(error) };
      }
      const problem = new SimProblem(500, 'server_error');
      return { status: 500, body: problemBody(problem) };
    }
  });
  return { results };
}

const READ_FIELDS = [
  'name',
  'params',
  'filter',
  'page',
  'size',
  'total',
  'after',
];

function readInputFrom(record: Record<string, unknown>): ReadInput {
  for (const key of Object.keys(record)) {
    if (!READ_FIELDS.includes(key)) {
      throw badRequest();
    }
  }
  return {
    name: record.name,
    params: record.params,
    filter: record.filter,
    page: record.page,
    size: record.size,
    total: record.total,
    after: record.after,
    hasAfter: 'after' in record,
    fromBody: true,
  };
}

function headerValue(
  headers: Record<string, string>,
  name: string,
): string | undefined {
  const lower = name.toLowerCase();
  for (const key of Object.keys(headers)) {
    if (key.toLowerCase() === lower) {
      return headers[key];
    }
  }
  return undefined;
}

function validIdempotencyKey(key: string): boolean {
  return /^[\x21-\x7e]{1,128}$/.test(key);
}

function validRequestId(value: string): boolean {
  return /^[A-Za-z0-9._-]{1,64}$/.test(value);
}

interface SimResponseLike {
  headers: Record<string, string>;
  bodyText: string;
}

function makeResponseLike(
  status: number,
  body: unknown,
  requestId: string,
  extraHeaders: Record<string, string>,
): { response: Response; record: SimulatedResponseRecord } {
  const headers: Record<string, string> = {
    'content-type':
      status >= 400
        ? 'application/problem+json; charset=utf-8'
        : 'application/json; charset=utf-8',
    'x-content-type-options': 'nosniff',
    'cache-control': 'no-store',
    'x-request-id': requestId,
    ...extraHeaders,
  };
  const bodyText = JSON.stringify(body);
  const response = {
    ok: status >= 200 && status < 300,
    status,
    statusText: STATUS_TEXT[status] || '',
    headers: {
      get: (name: string) => headers[name.toLowerCase()] ?? null,
    },
    json: () => Promise.resolve(JSON.parse(bodyText)),
    text: () => Promise.resolve(bodyText),
  } as unknown as Response;
  return {
    response,
    record: { status, headers, bodyText },
  };
}

function uploadSummary(body: unknown): string {
  if (typeof body === 'string') {
    return body;
  }
  const form = body as { get?: (key: string) => unknown };
  if (form && typeof form.get === 'function') {
    const parts: string[] = [];
    for (const key of ['file', 'folder', 'type']) {
      const value = form.get(key);
      if (value && typeof value === 'object') {
        const file = value as { name?: string; size?: number; type?: string };
        parts.push(
          key +
            '=' +
            (file.name || 'upload') +
            ' (' +
            String(file.size ?? 0) +
            ' bytes, ' +
            (file.type || 'unknown') +
            ')',
        );
      } else if (value !== null && value !== undefined) {
        parts.push(key + '=' + String(value));
      }
    }
    return parts.join('; ');
  }
  return body === undefined || body === null ? '' : String(body);
}

function handleUpload(
  state: State,
  headers: Record<string, string>,
  body: unknown,
): { status: number; body: Record<string, unknown> } {
  if (headerValue(headers, 'Idempotency-Key') !== undefined) {
    throw badRequest();
  }
  const form = body as {
    get?: (key: string) => unknown;
  } | null;
  if (!form || typeof form.get !== 'function') {
    throw badRequest();
  }
  const file = form.get('file') as
    | { name?: string; size?: number; type?: string }
    | string
    | null;
  const folder = form.get('folder');
  const type = form.get('type');
  if (!file || typeof file === 'string') {
    throw badRequest();
  }
  const fileName = file.name || '';
  const dot = fileName.lastIndexOf('.');
  const extension = dot > 0 ? fileName.substring(dot + 1).toLowerCase() : '';
  const mime = file.type || '';
  const typeHint = typeof type === 'string' ? type : '';
  const isImage =
    extension === 'png' ||
    extension === 'jpg' ||
    extension === 'jpeg' ||
    extension === 'gif' ||
    extension === 'webp' ||
    mime.startsWith('image/');
  if (folder !== 'images' || typeHint !== 'image' || !isImage) {
    throw new SimProblem(415, 'unsupported_type');
  }
  state.uploadSeq += 1;
  const storedExtension =
    extension || (mime.split('/')[1] || 'png').toLowerCase();
  const stored = 'simulated-' + state.uploadSeq + '.' + storedExtension;
  const path = 'images/' + stored;
  state.uploads.set(path, false);
  return {
    status: 201,
    body: {
      file: stored,
      folder: 'images',
      size: file.size ?? 0,
      path,
    },
  };
}

/**
 * Creates a fresh simulated backend. `reset()` restores the seed dataset,
 * clears idempotency keys, uploads and the exchange log, and restarts the
 * request-id/upload counters, so every example run is deterministic.
 */
export function createSimulatedBackend(): SimulatedBackend {
  const exchanges: SimulatedExchange[] = [];
  const idempotency = new Map<string, { fingerprint: string; body: unknown }>();
  let state: State = freshState();
  let requestSeq = 0;

  function freshState(): State {
    return {
      users: seedUsers(),
      orders: [],
      lines: [],
      uploads: new Map(),
      uploadSeq: 0,
    };
  }

  const simulatedFetch = (async (
    input: RequestInfo | URL,
    init?: RequestInit,
  ): Promise<Response> => {
    const url = String(input);
    const method = (init?.method || 'GET').toUpperCase();
    const headers: Record<string, string> = {};
    const rawHeaders = init?.headers as
      | Record<string, string>
      | undefined;
    if (rawHeaders && typeof rawHeaders === 'object') {
      for (const key of Object.keys(rawHeaders)) {
        headers[key] = String(rawHeaders[key]);
      }
    }
    const isUpload = /upload(\.|$|\?)/.test(url.split('?')[0]);
    const requestBodyText = isUpload
      ? uploadSummary(init?.body)
      : typeof init?.body === 'string'
        ? init.body
        : '';
    const requestRecord: SimulatedRequest = {
      method,
      url,
      headers,
      bodyText: requestBodyText,
    };

    const suppliedRequestId = headerValue(headers, 'X-Request-Id');
    const requestId =
      suppliedRequestId && validRequestId(suppliedRequestId)
        ? suppliedRequestId
        : String(++requestSeq).padStart(32, '0');

    const finish = (
      status: number,
      body: unknown,
      extraHeaders: Record<string, string> = {},
    ): Response => {
      const { response, record } = makeResponseLike(
        status,
        body,
        requestId,
        extraHeaders,
      );
      exchanges.push({ request: requestRecord, response: record });
      return response;
    };

    try {
      const version = headerValue(headers, 'X-JA-Version');
      if (version !== undefined && version !== '3' && version !== '2') {
        throw badRequest();
      }
      if (isUpload) {
        if (method !== 'POST') {
          throw new SimProblem(405, 'wrong_method');
        }
        const uploaded = handleUpload(state, headers, init?.body);
        return finish(uploaded.status, uploaded.body);
      }
      if (method === 'GET') {
        const parsed = new URL(url, 'http://simulated.invalid');
        const query = parsed.searchParams;
        const paramsRaw = query.get('params');
        const filterRaw = query.get('filter');
        let params: unknown;
        let filter: unknown;
        try {
          params = paramsRaw === null ? undefined : JSON.parse(paramsRaw);
        } catch {
          throw badRequest();
        }
        try {
          filter = filterRaw === null ? undefined : JSON.parse(filterRaw);
        } catch {
          throw badRequest();
        }
        const body = handleRead(state, {
          name: query.get('name') ?? undefined,
          params,
          filter,
          page: query.get('page') ?? undefined,
          size: query.get('size') ?? undefined,
          total: query.get('total') ?? undefined,
          after: query.get('after') ?? undefined,
          hasAfter: query.has('after'),
          fromBody: false,
        });
        return finish(200, body);
      }
      if (method !== 'POST') {
        throw new SimProblem(405, 'wrong_method');
      }
      let payload: unknown;
      try {
        payload = JSON.parse(typeof init?.body === 'string' ? init.body : '');
      } catch {
        throw badRequest();
      }
      if (!isPlainObject(payload)) {
        throw badRequest();
      }
      const shapes = ['read', 'reads', 'batch', 'name'].filter(
        (key) => key in payload,
      );
      if (shapes.length !== 1) {
        throw badRequest();
      }
      const isWriteShape = shapes[0] === 'name' || shapes[0] === 'batch';
      if (!isWriteShape && payload.uploads !== undefined) {
        throw badRequest();
      }

      const idempotencyKey = headerValue(headers, 'Idempotency-Key');
      if (isWriteShape && idempotencyKey !== undefined) {
        if (!validIdempotencyKey(idempotencyKey)) {
          throw badRequest();
        }
        const fingerprint = JSON.stringify(payload);
        const stored = idempotency.get(idempotencyKey);
        if (stored) {
          if (stored.fingerprint !== fingerprint) {
            throw new SimProblem(409, 'idempotency_mismatch');
          }
          return finish(200, stored.body, { 'idempotency-replayed': 'true' });
        }
      }

      let resultBody: Record<string, unknown>;
      if ('read' in payload) {
        if (!isPlainObject(payload.read)) {
          throw badRequest();
        }
        resultBody = handleRead(state, readInputFrom(payload.read));
      } else if ('reads' in payload) {
        resultBody = handleReads(state, payload.reads) as unknown as Record<
          string,
          unknown
        >;
      } else if ('batch' in payload) {
        resultBody = handleBatch(state, payload.batch, payload.uploads) as unknown as Record<
          string,
          unknown
        >;
      } else {
        const snap = snapshot(state);
        const params = payload.params === undefined ? {} : payload.params;
        if (!isPlainObject(params)) {
          throw badRequest();
        }
        try {
          const result = runWrite(state, payload.name, params, snap);
          claimUploads(state, payload.uploads, snap);
          resultBody = { ...result };
        } catch (error) {
          if (error instanceof SimProblem && error.code !== 'unknown_query') {
            restore(state, snap);
          }
          throw error;
        }
        if (idempotencyKey !== undefined) {
          idempotency.set(idempotencyKey, {
            fingerprint: JSON.stringify(payload),
            body: resultBody,
          });
        }
        return finish(200, resultBody);
      }
      if ('batch' in payload && idempotencyKey !== undefined) {
        idempotency.set(idempotencyKey, {
          fingerprint: JSON.stringify(payload),
          body: resultBody,
        });
      }
      return finish(200, resultBody);
    } catch (error) {
      if (error instanceof SimProblem) {
        return finish(error.status, problemBody(error));
      }
      const problem = new SimProblem(500, 'server_error');
      return finish(500, problemBody(problem));
    }
  }) as typeof fetch;

  return {
    fetch: simulatedFetch,
    reset: () => {
      state = freshState();
      idempotency.clear();
      exchanges.length = 0;
      requestSeq = 0;
    },
    exchanges,
  };
}
