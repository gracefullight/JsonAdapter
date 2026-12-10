<?php

declare(strict_types=1);

/**
 * Shared foundation for the JsonAdapter endpoints: configuration loading,
 * request parsing, JSON responses, logging and the authentication hook.
 * The behaviour these helpers implement is specified in
 * docs/backend-contract.md (repository root).
 */

final class JaError extends RuntimeException
{
    public function __construct(
        public readonly string $clientMessage,
        public readonly string $logDetail = '',
        public readonly int $status = 200,
    ) {
        parent::__construct($logDetail !== '' ? $logDetail : $clientMessage);
    }
}

/**
 * Loads config.php from the endpoint directory. The file is copied from
 * config.example.php and is git-ignored; it must return an array.
 */
function ja_load_config(string $dir): array
{
    $file = $dir . DIRECTORY_SEPARATOR . 'config.php';
    if (!is_file($file)) {
        throw new JaError(
            'server error',
            'config.php is missing; copy config.example.php to config.php',
            500,
        );
    }
    $config = require $file;
    if (!is_array($config)) {
        throw new JaError('server error', 'config.php must return an array', 500);
    }
    return $config;
}

/**
 * Builds the request payload the way the client sends it: a query string on
 * GET (jQuery $.param shapes, e.g. ja_filter[0][column]), a JSON body on the
 * write methods.
 */
function ja_request_payload(string $method): array
{
    if ($method === 'GET') {
        parse_str($_SERVER['QUERY_STRING'] ?? '', $payload);
        return $payload;
    }

    $raw = file_get_contents('php://input');
    if ($raw === false || $raw === '') {
        throw new JaError('bad request', 'request body is empty');
    }
    $payload = json_decode($raw, true);
    if (!is_array($payload)) {
        throw new JaError('bad request', 'request body is not a JSON object');
    }
    return $payload;
}

/**
 * Every response is JSON with the contract headers.
 */
function ja_send_json(int $status, array $body): void
{
    http_response_code($status);
    header('Content-Type: application/json; charset=utf-8');
    header('X-Content-Type-Options: nosniff');
    header('Cache-Control: no-store');
    echo json_encode($body, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
}

/**
 * Logs to the configured file, or to the SAPI error log. Details live here
 * only; clients get the generic messages of ja_error_response.
 */
function ja_log(?array $config, string $event, string $detail = ''): void
{
    $line = sprintf('[%s] json_adapter: %s', gmdate('c'), $event);
    if (isset($_SERVER['REMOTE_ADDR'])) {
        $line .= sprintf(' ip=%s', $_SERVER['REMOTE_ADDR']);
    }
    if ($detail !== '') {
        $line .= ' detail=' . str_replace(["\r", "\n"], ' ', $detail);
    }

    $file = is_array($config) ? ($config['log'] ?? null) : null;
    if (is_string($file) && $file !== '') {
        error_log($line . PHP_EOL, 3, $file);
        return;
    }
    error_log($line);
}

/**
 * The error body every refusal uses. With debug enabled (development only)
 * the internal detail is exposed so setup problems are visible.
 */
function ja_error_response(?array $config, string $message, string $detail = ''): array
{
    $body = ['code' => 0, 'message' => $message];
    if (is_array($config) && !empty($config['debug']) && $detail !== '') {
        $body['detail'] = $detail;
    }
    return $body;
}

/**
 * True when the site configured the authentication hook. Without it the
 * adapters refuse every write and every upload.
 */
function ja_auth_configured(array $config): bool
{
    return is_callable($config['auth']['hook'] ?? null);
}

/**
 * Calls the site's auth hook. It receives the request context and returns
 * true to allow; anything else (including a thrown error) refuses.
 */
function ja_call_auth_hook(array $config, string $method, bool $isWrite): bool
{
    $hook = $config['auth']['hook'] ?? null;
    if (!is_callable($hook)) {
        return false;
    }

    $context = [
        'method' => $method,
        'is_write' => $isWrite,
        'server' => $_SERVER,
        'headers' => ja_request_headers(),
    ];

    try {
        return (bool) $hook($context);
    } catch (Throwable $e) {
        ja_log($config, 'auth hook failed', $e->getMessage());
        return false;
    }
}

function ja_request_headers(): array
{
    if (function_exists('getallheaders')) {
        return getallheaders() ?: [];
    }
    $headers = [];
    foreach ($_SERVER as $name => $value) {
        if (str_starts_with($name, 'HTTP_')) {
            $key = str_replace('_', '-', strtolower(substr($name, 5)));
            $headers[ucwords($key, '-')] = $value;
        }
    }
    return $headers;
}

/**
 * Runs one endpoint: loads the config, lets the handler produce
 * array{0: int, 1: array{code: int, ...}}, and sends it as JSON. Handlers
 * catch their own expected errors; this catches the leftovers (mainly
 * configuration problems) so nothing but JSON ever leaves the endpoint.
 */
function ja_run_endpoint(callable $handler, string $dir): void
{
    $config = null;
    try {
        $config = ja_load_config($dir);
        [$status, $body] = $handler($config);
    } catch (JaError $e) {
        ja_log($config, 'refused: ' . $e->clientMessage, $e->logDetail);
        $status = $e->status;
        $body = ja_error_response($config, $e->clientMessage, $e->logDetail);
    } catch (Throwable $e) {
        $detail = get_class($e) . ': ' . $e->getMessage();
        ja_log($config, 'uncaught exception', $detail);
        $status = 500;
        $body = ja_error_response($config, 'server error', $detail);
    }
    ja_send_json($status, $body);
}
