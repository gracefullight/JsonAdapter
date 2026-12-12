<?php

declare(strict_types=1);

/**
 * JsonAdapter query endpoint. Deploy next to the built JsonAdapter script,
 * with a config.php beside it (copy config.example.php). The contract it
 * implements is docs/backend-contract.md in the repository root.
 *
 * A request without X-JA-Version is v3; X-JA-Version: 2 selects the legacy v2.
 */

require_once __DIR__ . '/src/http.php';
require_once __DIR__ . '/src/database.php';
require_once __DIR__ . '/src/query_v3.php';

ja_run_endpoint(static function (array $config): array {
    $method = $_SERVER['REQUEST_METHOD'] ?? 'GET';
    $headers = ja_request_headers();
    $version = ja_protocol_version($headers);
    if ($version === 'v3') {
        if ($method === 'GET') {
            parse_str($_SERVER['QUERY_STRING'] ?? '', $query);
            return ja_handle_query_v3($config, $method, $query, null, null, null, ja_request_header_value($headers, 'X-Request-Id'));
        }
        $rawBody = file_get_contents('php://input');
        return ja_handle_query_v3(
            $config,
            $method,
            [],
            $rawBody === false ? '' : $rawBody,
            ja_request_header_value($headers, 'Content-Type'),
            ja_request_header_value($headers, 'Idempotency-Key'),
            ja_request_header_value($headers, 'X-Request-Id'),
        );
    }
    return ja_handle_query($config, $method, ja_request_payload($method));
}, __DIR__);
