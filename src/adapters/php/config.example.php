<?php

declare(strict_types=1);

/**
 * JsonAdapter PHP adapter configuration.
 *
 * Copy this file to config.php (git-ignored) and adjust it. Setup and the
 * auth hook are described in README.md; the full contract lives in
 * ../../../docs/backend-contract.md.
 */

return [
    // true adds a `detail` field to error responses so setup problems are
    // visible. Development only: production keeps details in the log.
    'debug' => false,

    // Absolute path to a log file, or null to use the SAPI error log.
    'log' => null,

    // Host used when a request carries no ja_host (1.x pages never sent it).
    'default_host' => 'main',

    // Authentication hook the integrating site implements. v2 receives
    // array{method: string, is_write: bool, server: array, headers: array}
    // and allows the request on true. v3 receives the same context plus
    // operation ('read'|'write'|'upload') and name, and returns one of
    // three values: true (allow), false (deny -> 403) or null
    // (unauthenticated -> 401). On allow the hook may also supply server
    // parameter values (contract B.4/B.8): return
    // ['allow' => true, 'params' => ['userId' => 7]] and the adapter binds
    // them to the query's server_params. A hook returning the bare
    // true/false/null supplies nothing, so a query declaring server
    // parameters is refused with 403 forbidden until the hook supplies them.
    // While this is null the adapter refuses every
    // write and every upload (v2 and v3); reads still run, unauthenticated
    // — configure the hook when a query must not be exposed to anonymous
    // users. When set, the hook also guards reads.
    'auth' => [
        'hook' => null,
        // 'hook' => function (array $context): ?bool {
        //     // Read-and-close: session_start() without releasing the lock
        //     // makes PHP serialize every later request from this user
        //     // until this script ends. The hook only reads the session, so
        //     // release the lock at once and let parallel requests run.
        //     // (Equivalently: session_start(); ...; session_write_close().)
        //     session_start(['read_and_close' => true]);
        //     if (empty($_SESSION['user'])) {
        //         // v3 maps null to 401; v2 refuses anything but true.
        //         return null;
        //     }
        //     if (($context['operation'] ?? ($context['is_write'] ? 'write' : 'read')) === 'read') {
        //         return true;
        //     }
        //     // Same-origin check for writes and uploads: compare the exact
        //     // origin (scheme + host + port), never a prefix — a prefix check
        //     // would let https://your-site.example.evil.com through.
        //     $allowedOrigins = ['https://your-site.example'];
        //     $origin = $context['headers']['Origin'] ?? '';
        //     if ($origin === '' && isset($context['headers']['Referer'])) {
        //         $parts = parse_url($context['headers']['Referer']);
        //         $origin = isset($parts['scheme'], $parts['host'])
        //             ? $parts['scheme'] . '://' . $parts['host']
        //               . (isset($parts['port']) ? ':' . $parts['port'] : '')
        //             : '';
        //     }
        //     // No Origin and no Referer: refuse the write.
        //     return $origin !== '' && in_array($origin, $allowedOrigins, true);
        // },
    ],

    // Read paging bounds.
    'paging' => [
        'default_size' => 20,
        'max_size' => 100,
    ],

    // Longest value list an in/notin filter may carry.
    'filters' => [
        'max_in_values' => 100,
    ],

    // Databases and their allowlisted queries. SQL uses ? placeholders;
    // every value is bound, never concatenated. A query that accepts
    // dynamic conditions contains the {filters} marker exactly once —
    // filters sent to a query without the marker are refused.
    'hosts' => [
        'main' => [
            'dsn' => 'mysql:host=localhost;dbname=app;charset=utf8mb4',
            'user' => 'app',
            'password' => 'change-me',
            // Extra PDO options (optional).
            'options' => [],
            // Idempotency table for v3 keyed writes (contract B.2.4): the
            // site creates this table in THIS connection's database and names
            // it here; the adapter never creates or cleans it. A v3 write or
            // batch carrying an Idempotency-Key header is refused with 400
            // while this is unset, and an invalid identifier here is 500.
            //     CREATE TABLE ja_idempotency_keys (
            //       idempotency_key VARCHAR(128) NOT NULL PRIMARY KEY,
            //       fingerprint TEXT NOT NULL,
            //       response_body MEDIUMTEXT NULL,
            //       created_at TIMESTAMP NOT NULL
            //     );
            // ('idempotency_table' => 'ja_idempotency_keys',)
            'idempotency_table' => null,
            'queries' => [
                // read (getDBFunc): one positional parameter
                'getUser' => [
                    'sql' => 'SELECT id, name, age FROM users WHERE id = ?',
                    'filters' => ['id', 'name', 'age'],
                ],
                // read with dynamic conditions
                'searchUsers' => [
                    'sql' => 'SELECT id, name, age FROM users WHERE {filters}',
                    'filters' => ['name', 'age', 'created_at'],
                ],
                // write (setDBFunc on POST/PUT/DELETE)
                'insertUser' => [
                    'sql' => 'INSERT INTO users (name, age) VALUES (?, ?)',
                    'write' => true,
                ],
                'updateUser' => [
                    'sql' => 'UPDATE users SET name = ? WHERE {filters}',
                    'write' => true,
                    'filters' => ['id', 'name'],
                ],
                'deleteUser' => [
                    'sql' => 'DELETE FROM users WHERE {filters}',
                    'write' => true,
                    'filters' => ['id'],
                ],
                // opt-in custom query (ja_type=getDBCust); off by default
                'monthlyReport' => [
                    'sql' => 'SELECT name, age FROM users WHERE age > ?',
                    'custom' => true,
                ],
            ],
        ],
    ],

    // Protocol v3 (X-JA-Version: 3). The client sends only a query `name`
    // and `params`; the definition below decides kind, connection, SQL,
    // allowed parameter names and allowed filter columns. SQL uses named
    // placeholders (:name); every value is bound, never concatenated.
    // Reads are GET (params/filter/page/size in the query string); writes
    // are POST with a JSON body {name, params}. A {batch: [...]} body runs
    // 1 to 50 write steps — each a query below with kind write, all on one
    // connection — in ONE transaction (all or nothing; contract B.2.3).
    // See ../../../docs/backend-contract.md Part B.
    'v3' => [
        // Optional shared query manifest (contract B.3.2): path to one
        // neutral JSON file whose `queries` object holds the v3 definitions
        // (kind/connection/sql/params/server_params/array_params/filters/
        // keyset/timeout) every adapter can load. Connections are named in
        // the file — no secrets belong there; this config keeps the DSNs,
        // credentials, upload and idempotency settings. Inline queries below
        // keep working alongside it; a name declared in both places is a
        // configuration problem (the check reports it, that query answers
        // 500). A missing or unparsable manifest is reported by the check
        // and makes only the manifest queries unavailable. The JSON Schema
        // lives at ../../../docs/query-manifest.schema.json.
        // 'manifest' => '/srv/app/queries.manifest.json',
        // Optional default query time limit in whole seconds for every v3
        // query (contract B.3.1); a query's own 'timeout' overrides it.
        // Unset means no limit. PHP enforcement is per PDO driver: pgsql
        // (SET LOCAL statement_timeout inside a transaction), mysql
        // (MAX_EXECUTION_TIME, SELECT statements only) and sqlsrv (the
        // query-timeout attribute) enforce it; sqlite and every other
        // driver do NOT — the configuration check reports that.
        // 'query_timeout' => 30,
        'queries' => [
            // read with named params and filters. contains the {filters}
            // marker exactly once (after WHERE) when it accepts filters;
            // filters sent to a query without it are refused.
            'getUser' => [
                'kind' => 'read',
                'connection' => 'main',
                'sql' => 'SELECT id, name, age FROM users WHERE id = :id',
                'params' => ['id'],
                // Optional per-statement time limit in whole seconds
                // (contract B.3.1); overrides v3.query_timeout. A statement
                // stopped by it answers 504 timeout where the driver
                // reports it. Unset means no limit.
                // 'timeout' => 10,
            ],
            // array_params: the client sends a JSON array of scalars for
            // `ids` and the adapter expands :ids into one bound placeholder
            // per element (e.g. WHERE id IN (:ids)). An empty list, more
            // than filters.max_in_values elements, a non-scalar element, or
            // a scalar sent here is refused with 400 bad_request.
            'getUsersByIds' => [
                'kind' => 'read',
                'connection' => 'main',
                'sql' => 'SELECT id, name, age FROM users WHERE id IN (:ids)',
                'params' => ['ids'],
                'array_params' => ['ids'],
            ],
            // server_params: values come only from the auth hook, never from
            // the client (a client sending one is refused with 400). The
            // hook supplies them on allow (see 'auth' above); a declared
            // server parameter the hook did not supply is 403 forbidden and
            // the query never runs.
            'getOwnUser' => [
                'kind' => 'read',
                'connection' => 'main',
                'sql' => 'SELECT id, name, age FROM users WHERE id = :userId',
                'params' => [],
                'server_params' => ['userId'],
            ],
            'listUsers' => [
                'kind' => 'read',
                'connection' => 'main',
                'sql' => 'SELECT id, name, age, created_at FROM users WHERE {filters} ORDER BY id',
                'params' => [],
                'filters' => ['id', 'name', 'age', 'created_at'],
            ],
            // keyset: cursor paging on reads (contract B.6). Ordered list of
            // 1 to 3 {column, order} entries; the client selects it with
            // `after` (empty for the first page, then the page.next cursor).
            // The columns MUST be NOT NULL and together identify a row
            // uniquely — end with a unique key (here the primary key id).
            'listUsersKeyset' => [
                'kind' => 'read',
                'connection' => 'main',
                'sql' => 'SELECT id, name, age, created_at FROM users WHERE {filters}',
                'params' => [],
                'filters' => ['id', 'name', 'age', 'status', 'created_at'],
                'keyset' => [
                    ['column' => 'created_at', 'order' => 'desc'],
                    ['column' => 'id', 'order' => 'desc'],
                ],
            ],
            // write: the WHERE clause (if any) belongs to the definition;
            // clients cannot send filters.
            'updateUser' => [
                'kind' => 'write',
                'connection' => 'main',
                'sql' => 'UPDATE users SET name = :name WHERE id = :id',
                'params' => ['name', 'id'],
            ],
            'createUser' => [
                'kind' => 'write',
                'connection' => 'main',
                'sql' => 'INSERT INTO users (name, age) VALUES (:name, :age)',
                'params' => ['name', 'age'],
            ],
            // write with an array parameter: statuses are bound per element
            'deactivateUsers' => [
                'kind' => 'write',
                'connection' => 'main',
                'sql' => "UPDATE users SET status = 'inactive' WHERE id IN (:ids)",
                'params' => ['ids'],
                'array_params' => ['ids'],
            ],
        ],
    ],

    // Uploads: the policy lives here; client claims are ignored.
    'uploads' => [
        // folder name the client sends => server directory (+ optional
        // public url served by the application). Keep dir outside the web
        // root, or disable script execution in it.
        'folders' => [
            'doc' => [
                'dir' => '/srv/storage/uploads/doc',
                'url' => '/storage/uploads/doc',
            ],
        ],
        // type hint used when the client sends no type
        'default_type' => 'document',
        // Upload tracking for v3 (contract B.9): opt-in. The site creates
        // the table in the named connection's database; a successful v3
        // upload then inserts its row (path, unclaimed, now) before
        // answering 201, the response gains a `path` field ("<folder>/<file>")
        // a later write/batch claims with its top-level "uploads" array, and
        // each v3 upload opportunistically sweeps unclaimed files older than
        // ttl_hours (default 24; sweep interval and per-sweep bound are fixed
        // by the contract). Without this block nothing changes: no `path`
        // field, and a write carrying "uploads" is refused with 400.
        //     CREATE TABLE ja_uploads (
        //       path VARCHAR(512) NOT NULL PRIMARY KEY,
        //       claimed TINYINT NOT NULL DEFAULT 0,
        //       created_at TIMESTAMP NOT NULL
        //     );
        'tracking' => null,
        // 'tracking' => ['connection' => 'main', 'table' => 'ja_uploads', 'ttl_hours' => 24],
        // rule groups keyed by the client type hint
        'types' => [
            'image' => [
                'extensions' => ['jpg', 'jpeg', 'png', 'gif', 'webp'],
                'mime_types' => ['image/jpeg', 'image/png', 'image/gif', 'image/webp'],
                'max_size' => 10485760,
                'max_width' => 4000,
                'max_height' => 4000,
            ],
            'document' => [
                'extensions' => ['pdf', 'txt', 'csv'],
                'mime_types' => ['application/pdf', 'text/plain', 'text/csv'],
                'max_size' => 20971520,
            ],
        ],
    ],
];
