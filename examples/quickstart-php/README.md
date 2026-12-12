# JsonAdapter quickstart (PHP)

A minimal, runnable site: one HTML page that lists, adds and edits rows
through the real client library and the real PHP adapter, over a SQLite
database. It needs only PHP (8.2 or newer, with `pdo_sqlite`) — no web
server to install, no Composer, no database server.

## Run it in two commands

From the repository root:

```bash
php examples/quickstart-php/seed.php
php -S localhost:8000 -t .
```

Then open <http://localhost:8000/examples/quickstart-php/>.

Two one-time prerequisites:

- Build the client once, from the repository root: `npm run build`. The
  page loads `dist/json-adapter.js` (the IIFE build the library build
  emits, global `db`).
(No other setup: `endpoint.php` loads the adapter from
`src/adapters/php` in this checkout — referenced in place, not copied —
and hands it this folder's `config.php`.)

## What each file is

| File | What it is |
| --- | --- |
| `seed.php` | Creates `data.sqlite` next to it with a `users` table and five seed rows. Safe to re-run: it drops and recreates the table. |
| `config.php` | The adapter's configuration, loaded by the adapter from the endpoint's directory: the SQLite DSN, the auth hook (see Safety), paging bounds and the v3 query allowlist (`listUsers` with a filter and page paging, `listUsersKeyset` with keyset paging, `getUser`, `insertUser`, `updateUser`). |
| `endpoint.php` | The local endpoint: loads the adapter sources from `src/adapters/php` (referenced in place, not copied) and runs the same v2/v3 request handler `json_adapter.php` uses, with this folder's `config.php`. Served at `/endpoint.php`. |
| `index.html` | The whole page: it configures the client, lists users with a status filter and paging, adds a user, and edits a row in place. |
| `data.sqlite` | Created by `seed.php`; git-ignored. Delete it any time and re-seed. |

The page calls, among others:

```js
db.configure({ endpoint: 'endpoint.php' });
const { data, page } = await db.query('listUsers', {}, {
  filter: [db.where('status', 'eq', 'active')],
  page: 1,
  size: 5,
});
await db.mutate('insertUser', { name: 'Ada', age: 36 });
await db.mutate('updateUser', { id: 7, name: 'Grace', age: 33 });
```

## Point the same page at another adapter

The client calls do not change; only the endpoint (and the server-side
config) do. Serve one of the other adapters and set its endpoint:

| Adapter | Endpoint to configure | Where its config lives |
| --- | --- | --- |
| PHP (this example) | `endpoint.php` (locally; `json_adapter.php` when deployed as-is) | `examples/quickstart-php/config.php` |
| .NET | `/json_adapter` | `src/adapters/cs/JsonAdapter/appsettings.json` (`JsonAdapter.V3.Queries`) |
| JSP | `json_adapter.jsp` | `src/adapters/jsp/src/main/resources/jsonadapter.example.jsonc` |
| Classic ASP | `json_adapter.asp` | `config.asp` (see `src/adapters/asp/config.example.asp`) |

Define the same query names (`listUsers`, `getUser`, `insertUser`,
`updateUser`) in that adapter's v3 config and the unchanged page code
works against it. The [demo site](../../site/README.md) shows each
adapter's config side by side.

## Safety: local use only

This example is for your own machine. Please read this before copying it:

- The auth hook in `config.php` is a placeholder that allows every
  request. That is where your site's own session check goes: return
  `null` (401) when there is no signed-in user, `true` for reads, and
  for writes require an exact same-origin match (compare the full
  `Origin`, never a prefix). The production shape is documented in
  `src/adapters/php/config.example.php` and in
  [docs/backend-contract.md](../../docs/backend-contract.md) B.8.
- `debug` is on so setup problems are visible; turn it off on any real
  site (error `detail` fields then stay in the server log).
- PHP's built-in server and a writable SQLite file are development
  tools. On a real site, serve the adapter from your normal web server,
  keep upload directories out of the web root, and give the database
  real credentials through your deployment's own config.
- The built-in server binds to `localhost` above; do not expose it to a
  network.

Deleting `data.sqlite` and re-running `seed.php` resets the example.
