<?php

declare(strict_types=1);

/**
 * JsonAdapter upload endpoint. Deploy next to the built JsonAdapter script,
 * with a config.php beside it (copy config.example.php). The contract it
 * implements is docs/backend-contract.md in the repository root.
 */

require_once __DIR__ . '/src/http.php';
require_once __DIR__ . '/src/upload_handler.php';

ja_run_endpoint(static function (array $config): array {
    $method = $_SERVER['REQUEST_METHOD'] ?? 'GET';
    if ($method !== 'POST') {
        throw new JaError('method not allowed', "upload.php got $method", 405);
    }
    return ja_handle_upload($config, $_FILES, $_POST);
}, __DIR__);
