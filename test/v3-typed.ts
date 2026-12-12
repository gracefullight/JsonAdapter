import type { TypedJsonAdapter } from '../src/v3/typed';
import { createTypedClient } from '../src/v3/typed';

/**
 * A generated table in the shape `json-adapter-gen-types` emits (contract
 * B.3.3): one read with a declared row and a typed parameter, one read
 * with a filter allowlist and no row hint, one keyset read, one array
 * read, one server-parameter read, and one write. The assertions below
 * pin what the typed client accepts and refuses at compile time; the
 * runtime delegation is exercised in test/v3-typed.test.ts. This file is
 * type-only: `tsc --noEmit` (which includes this directory through the
 * test tsconfig below) is its test runner, vitest does not run it.
 */
interface TestQueries {
  getUser: {
    kind: 'read';
    params: { id: number };
    filters: never;
    keyset: false;
    row: { id: number; name: string; age: number; status: string };
  };
  listUsers: {
    kind: 'read';
    params: { status: string };
    filters: 'id' | 'name' | 'age' | 'status';
    keyset: false;
    row: Record<string, unknown>;
  };
  listUsersKeyset: {
    kind: 'read';
    params: Record<string, never>;
    filters: 'id' | 'age';
    keyset: true;
    row: Record<string, unknown>;
  };
  getUsersByIds: {
    kind: 'read';
    params: { ids: Array<number> };
    filters: never;
    keyset: false;
    row: Record<string, unknown>;
  };
  insertUser: {
    kind: 'write';
    params: { name: string; age: number; status: string };
    filters: never;
    keyset: false;
  };
  getOwnUser: {
    kind: 'read';
    params: Record<string, never>;
    filters: never;
    keyset: false;
    row: Record<string, unknown>;
  };
}

type Db = TypedJsonAdapter<TestQueries>;

export function typedCalls(db: Db): void {
  // A valid call compiles: declared name, declared (required) parameters.
  void db.query('getUser', { id: 7 });
  void db.query('getUser', { id: 7 }, { page: 1, size: 20 });
  void db.query('listUsersKeyset', {}, { after: null });
  void db.query('listUsersKeyset', {}, { after: 'cursor', size: 5 });
  void db.query('getUsersByIds', { ids: [1, 2, 3] });
  void db.query('getOwnUser', {});
  void db.mutate('insertUser', { name: 'Ada', age: 30, status: 'active' });
  void db.batch([
    { name: 'insertUser', params: { name: 'Ada', age: 30, status: 'active' } },
  ]);
  void db.queryAll([
    { name: 'getUser', params: { id: 7 } },
    { name: 'listUsersKeyset', params: {}, after: null },
  ]);
  void db.queryKeysetPages('listUsersKeyset', {});
  void db.where('listUsers', 'age', 'gte', 18);

  // The row type: a declared row shape types the resolved rows.
  void db.query('getUser', { id: 7 }).then((rows) => {
    const name: string = rows[0].name;
    const age: number = rows[0].age;
    void name;
    void age;
  });

  // @ts-expect-error a wrong (undeclared) query name is a compile error
  void db.query('getUsr', { id: 7 });

  // @ts-expect-error a missing declared parameter is a compile error
  void db.query('getUser', {});

  // @ts-expect-error an extra (undeclared) parameter is a compile error
  void db.query('getUser', { id: 7, extra: 1 });

  // @ts-expect-error a scalar passed for an array parameter is a compile error
  void db.query('getUsersByIds', { ids: 7 });

  // @ts-expect-error an array passed for a scalar parameter is a compile error
  void db.query('getUser', { id: [7] });

  // @ts-expect-error a write query cannot be read with query
  void db.query('insertUser', { name: 'Ada', age: 30, status: 'active' });

  // @ts-expect-error a read query cannot be mutated
  void db.mutate('getUser', { id: 7 });

  // @ts-expect-error after is refused on a query without a keyset
  void db.query('getUser', { id: 7 }, { after: null });

  // @ts-expect-error a filter column outside the allowlist is a compile error
  void db.where('listUsers', 'created_at', 'eq', '2026-01-01');

  // @ts-expect-error a server parameter is never a client parameter
  void db.query('getOwnUser', { userId: 7 });

  // @ts-expect-error a read query cannot be a batch step
  void db.batch([{ name: 'getUser', params: { id: 7 } }]);

  // @ts-expect-error a batch step missing a declared parameter is a compile error
  void db.batch([{ name: 'insertUser', params: { name: 'Ada' } }]);

  void db.queryAll([
    // @ts-expect-error queryAll refuses a write query name
    { name: 'insertUser', params: { name: 'Ada', age: 30, status: 'active' } },
  ]);
}

export const typedDb = createTypedClient<TestQueries>();
