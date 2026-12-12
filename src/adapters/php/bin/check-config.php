<?php

declare(strict_types=1);

/**
 * The v3 configuration check (docs/backend-contract.md, Part B "configuration
 * check"): validates every v3 query definition in a config file ahead of
 * requests and prints the complete list of problems, one per line.
 *
 * Usage: php src/adapters/php/bin/check-config.php path/to/config.php
 *
 * Exits 0 when the configuration is valid, 1 when any problem is found (or
 * the config cannot be loaded). Run it as a deploy step; it never opens a
 * database connection.
 */

if (PHP_SAPI !== 'cli') {
    // STDERR does not exist outside the CLI SAPI; answer a plain 404 with no
    // output instead of a fatal error if this file is ever reached by a web
    // request.
    http_response_code(404);
    exit;
}

$configPath = $argv[1] ?? null;
if ($configPath === null || $configPath === '') {
    fwrite(STDERR, "usage: php src/adapters/php/bin/check-config.php path/to/config.php\n");
    exit(2);
}
if (!is_file($configPath)) {
    fwrite(STDERR, "config file not found: $configPath\n");
    exit(1);
}

require_once __DIR__ . '/../src/http.php';
require_once __DIR__ . '/../src/database.php';
require_once __DIR__ . '/../src/query_v3.php';
require_once __DIR__ . '/../src/check_v3.php';

$config = require $configPath;
if (!is_array($config)) {
    fwrite(STDERR, "config must return an array: $configPath\n");
    exit(1);
}

$problems = ja_v3_check_config($config);
if ($problems !== []) {
    foreach ($problems as $problem) {
        fwrite(STDOUT, $problem . PHP_EOL);
    }
    fwrite(STDERR, count($problems) . ' v3 configuration problem(s) found in ' . $configPath . PHP_EOL);
    exit(1);
}

fwrite(STDOUT, 'v3 configuration is valid: ' . $configPath . PHP_EOL);
exit(0);
