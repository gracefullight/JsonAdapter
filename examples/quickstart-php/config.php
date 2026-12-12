<?php

declare(strict_types=1);

/**
 * JsonAdapter PHP adapter configuration for the quickstart example.
 *
 * This is the site's own config file: the adapter loads `config.php` from
 * the directory of its endpoint (json_adapter.php). The endpoint itself
 * stays in place in src/adapters/php — the small wrapper next to this
 * file (endpoint.php) loads it from there and hands it this directory, so
 * nothing is copied.
 *
 * The `main` host points at the SQLite file seed.php creates. Swap the
 * DSN for your real database the same way config.example.php does; the
 * query definitions below are the whole allowlist: the client can only
 * ever run these named queries, with bound :name parameters.
 */

$dbFile = __DIR__ . DIRECTORY_SEPARATOR . 'data.sqlite';

return [
    // Development only: adds a `detail` field to error responses so setup
    // problems are visible here. Keep it off on a real site.
    'debug' => true,
    'log' => null,
    'default_host' => 'main',

    // Auth hook: where this site's own session check goes.
    //
    // The adapter refuses every write (and every upload) while no hook is
    // configured; reads run unauthenticated unless a hook is set. This
    // example configures a hook so writes work — but the hook below
    // allows everyone. Replace it with your real session check, for
    // example: start the session read-and-close, return null when
    // $_SESSION['user'] is empty (401 unauthenticated), true for reads,
    // and for writes require the exact Origin (or Referer origin) to
    // match your site's origin — never a prefix — exactly as
    // src/adapters/php/config.example.php shows. Key the hook on
    // $context['operation'], not the HTTP method: reads can arrive over
    // POST too (body reads, batch reads).
    //
    // For local use only: see the README's safety note.
    'auth' => [
        'hook' => static function (array $context): bool {
            return true;
        },
    ],

    'paging' => [
        'default_size' => 20,
        'max_size' => 100,
    ],
    'filters' => [
        'max_in_values' => 100,
    ],

    'hosts' => [
        'main' => [
            'dsn' => 'sqlite:' . $dbFile,
            'user' => '',
            'password' => '',
            'options' => [],
            // The site creates this table itself (the adapter never
            // creates it). Keyed writes are refused with 400 while it
            // is unset; see the CREATE TABLE in
            // src/adapters/php/config.example.php.
            'idempotency_table' => null,
            'queries' => [],
        ],
    ],

    // Protocol v3 queries (the client sends only name + params).
    'v3' => [
        'queries' => [
            'listUsers' => [
                'kind' => 'read',
                'connection' => 'main',
                'sql' => 'SELECT id, name, age, status, created_at FROM users WHERE {filters} ORDER BY id',
                'params' => [],
                'filters' => ['id', 'name', 'age', 'status', 'created_at'],
            ],
            'listUsersKeyset' => [
                'kind' => 'read',
                'connection' => 'main',
                'sql' => 'SELECT id, name, age, status, created_at FROM users WHERE {filters}',
                'params' => [],
                'filters' => ['id', 'name', 'age', 'status', 'created_at'],
                // Keyset columns must be NOT NULL and together unique:
                // created_at, then the primary key.
                'keyset' => [
                    ['column' => 'created_at', 'order' => 'desc'],
                    ['column' => 'id', 'order' => 'desc'],
                ],
            ],
            'getUser' => [
                'kind' => 'read',
                'connection' => 'main',
                'sql' => 'SELECT id, name, age, status, created_at FROM users WHERE id = :id',
                'params' => ['id'],
            ],
            'insertUser' => [
                'kind' => 'write',
                'connection' => 'main',
                'sql' => "INSERT INTO users (name, age, status, created_at) VALUES (:name, :age, 'active', date('now'))",
                'params' => ['name', 'age'],
            ],
            'updateUser' => [
                'kind' => 'write',
                'connection' => 'main',
                'sql' => 'UPDATE users SET name = :name, age = :age WHERE id = :id',
                'params' => ['name', 'age', 'id'],
            ],
        ],
    ],

    // Uploads are not part of this example; the policy block stays minimal
    // so the adapter's config shape is complete.
    'uploads' => [
        'folders' => [],
        'default_type' => 'document',
        'tracking' => null,
        'types' => [],
    ],
];
