<?php

declare(strict_types=1);

/**
 * JsonAdapter query endpoint. Deploy next to the built JsonAdapter script,
 * with a config.php beside it (copy config.example.php). The contract it
 * implements is docs/backend-contract.md in the repository root.
 */

require_once __DIR__ . '/src/http.php';
require_once __DIR__ . '/src/database.php';

ja_run_endpoint(static function (array $config): array {
    $method = $_SERVER['REQUEST_METHOD'] ?? 'GET';
    return ja_handle_query($config, $method, ja_request_payload($method));
}, __DIR__);
