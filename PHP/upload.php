<?php

declare(strict_types=1);

/**
 * JsonAdapter upload endpoint. Deploy next to the built JsonAdapter script,
 * with a config.php beside it (copy config.example.php). The contract it
 * implements is docs/backend-contract.md in the repository root.
 *
 * A request without X-JA-Version is v3; X-JA-Version: 2 selects the legacy v2.
 */

require_once __DIR__ . '/src/http.php';
require_once __DIR__ . '/src/upload_handler.php';

ja_run_endpoint(static function (array $config): array {
    $method = $_SERVER['REQUEST_METHOD'] ?? 'GET';
    $version = ja_protocol_version(ja_request_headers());
    if ($version === 'v3') {
        if ($method !== 'POST') {
            throw new JaV3Problem('Wrong method', 405, 'wrong_method', "upload.php got $method");
        }
        return ja_handle_upload_v3($config, $_FILES, $_POST, true, ja_request_header_value(ja_request_headers(), 'Idempotency-Key'), ja_request_header_value(ja_request_headers(), 'X-Request-Id'));
    }
    if ($method !== 'POST') {
        throw new JaError('method not allowed', "upload.php got $method", 405);
    }
    return ja_handle_upload($config, $_FILES, $_POST);
}, __DIR__);
