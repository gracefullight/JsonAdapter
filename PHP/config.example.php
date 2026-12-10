<?php

declare(strict_types=1);

/**
 * JsonAdapter PHP adapter configuration.
 *
 * Copy this file to config.php (git-ignored) and adjust it. Setup and the
 * auth hook are described in README.md; the full contract lives in
 * ../docs/backend-contract.md.
 */

return [
    // true adds a `detail` field to error responses so setup problems are
    // visible. Development only: production keeps details in the log.
    'debug' => false,

    // Absolute path to a log file, or null to use the SAPI error log.
    'log' => null,

    // Host used when a request carries no ja_host (1.x pages never sent it).
    'default_host' => 'main',

    // Authentication hook the integrating site implements. It receives
    // array{method: string, is_write: bool, server: array, headers: array}
    // and returns true to allow the request. While this is null the adapter
    // refuses every write and every upload; reads still run, unauthenticated
    // — configure the hook when a query must not be exposed to anonymous
    // users. When set, the hook also guards reads.
    'auth' => [
        'hook' => null,
        // 'hook' => function (array $context): bool {
        //     session_start();
        //     if (empty($_SESSION['user'])) {
        //         return false;
        //     }
        //     if (!$context['is_write']) {
        //         return true;
        //     }
        //     // Same-origin check for writes: compare the exact origin
        //     // (scheme + host + port), never a prefix — a prefix check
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
