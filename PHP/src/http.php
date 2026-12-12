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
    /**
     * @param string|null $problemCode stable v3 code (too_large, unsupported_type, …)
     *   carried so v3 handlers map refusals by code instead of parsing log text
     * @param int|null $problemStatus the v3 HTTP status for that code
     */
    public function __construct(
        public readonly string $clientMessage,
        public readonly string $logDetail = '',
        public readonly int $status = 200,
        public readonly ?string $problemCode = null,
        public readonly ?int $problemStatus = null,
    ) {
        parent::__construct($logDetail !== '' ? $logDetail : $clientMessage);
    }
}

final class JaV3Problem extends RuntimeException
{
    public function __construct(
        public readonly string $title,
        public readonly int $status,
        public readonly string $errorCode,
        string $detail = '',
        // Batch failures only (contract B.2.3): the zero-based failing step
        // index, emitted as the problem body's `step` field when set.
        public readonly ?int $step = null,
    ) {
        parent::__construct($detail);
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
 * The request id of the v3 request being handled (contract B.8), or null
 * outside one: v2 requests never set it, so v2 responses, log lines and
 * hook contexts stay byte-for-byte as before. Set once per v3 request by
 * ja_set_request_id(); read by the response sender, the logger and the v3
 * auth hook context.
 */
function ja_current_request_id(): ?string
{
    $id = $GLOBALS['JA_V3_REQUEST_ID'] ?? null;
    return is_string($id) && $id !== '' ? $id : null;
}

function ja_set_request_id(string $id): void
{
    $GLOBALS['JA_V3_REQUEST_ID'] = $id;
}

/** Clears the request id (a v3 request has ended); v2 handling never sets one. */
function ja_clear_request_id(): void
{
    unset($GLOBALS['JA_V3_REQUEST_ID']);
}

/** True when $value is a usable client request id (contract B.8): 1 to 64 characters from A-Z a-z 0-9 . _ -. */
function ja_request_id_valid(?string $value): bool
{
    return $value !== null && preg_match('/^[A-Za-z0-9._-]{1,64}$/', $value) === 1;
}

/** A fresh random request id (contract B.8): 32 lowercase hex characters from random_bytes(). */
function ja_generate_request_id(): string
{
    return bin2hex(random_bytes(16));
}

/**
 * The request id for this request: the client-supplied X-Request-Id header
 * verbatim when it has the valid shape, otherwise a freshly generated one.
 * An invalid value is ignored, never a refusal.
 */
function ja_resolve_request_id(?string $headerValue): string
{
    return ja_request_id_valid($headerValue) ? $headerValue : ja_generate_request_id();
}

/**
 * Every response is JSON with the contract headers. A v3 request id set for
 * this request rides along as X-Request-Id; v2 responses never carry it.
 */
function ja_send_json(int $status, array $body, string $contentType = 'application/json; charset=utf-8', array $extraHeaders = []): void
{
    http_response_code($status);
    header('Content-Type: ' . $contentType);
    header('X-Content-Type-Options: nosniff');
    header('Cache-Control: no-store');
    $requestId = ja_current_request_id();
    if ($requestId !== null) {
        header('X-Request-Id: ' . $requestId);
    }
    foreach ($extraHeaders as $name => $value) {
        header($name . ': ' . $value);
    }
    echo json_encode($body, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
}

function ja_send_problem(int $status, array $body): void
{
    ja_send_json($status, $body, 'application/problem+json; charset=utf-8');
}

function ja_v3_error_body(?array $config, string $title, int $status, string $code, string $detail = '', ?int $step = null): array
{
    $body = [
        'type' => 'about:blank',
        'title' => $title,
        'status' => $status,
        'code' => $code,
    ];
    // Batch failures (contract B.2.3) name the failing step; every other
    // problem omits the field.
    if ($step !== null) {
        $body['step'] = $step;
    }
    if (is_array($config) && !empty($config['debug']) && $detail !== '') {
        $body['detail'] = $detail;
    }
    return $body;
}

function ja_request_header_value(array $headers, string $name): ?string
{
    $needle = strtolower($name);
    foreach ($headers as $key => $value) {
        if (!is_string($key)) {
            continue;
        }
        if (strtolower($key) === $needle) {
            if (is_array($value)) {
                $value = $value[0] ?? null;
            }
            return is_string($value) ? $value : null;
        }
    }
    return null;
}

/**
 * Returns 'v3' when the header is missing or "3", 'v2' for "2", or throws
 * JaV3Problem for any other present value.
 */
function ja_protocol_version(array $headers): string
{
    $value = ja_request_header_value($headers, 'X-JA-Version');
    if ($value === null || $value === '3') {
        return 'v3';
    }
    if ($value === '2') {
        return 'v2';
    }
    throw new JaV3Problem('Bad request', 400, 'bad_request', 'unsupported X-JA-Version value');
}

/**
 * Logs to the configured file, or to the SAPI error log. Details live here
 * only; clients get the generic messages of ja_error_response.
 */
function ja_log(?array $config, string $event, string $detail = ''): void
{
    $line = sprintf('[%s] json_adapter: %s', gmdate('c'), $event);
    $requestId = ja_current_request_id();
    if ($requestId !== null) {
        $line .= sprintf(' request_id=%s', $requestId);
    }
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
 * Calls the site's auth hook. Returns one of:
 * - 'allow'
 * - 'deny'
 * - 'unauthenticated'
 * - 'missing' (no hook configured)
 *
 * PHP hook contract: true => allow, false => deny, null => unauthenticated.
 * Exceptions are treated as deny (logged). This preserves v2 boolean hooks.
 */
function ja_auth_decision(array $config, string $method, bool $isWrite, string $operation = '', ?string $name = null): string
{
    return ja_auth_outcome($config, $method, $isWrite, $operation, $name)['decision'];
}

/**
 * Calls the site's auth hook once and returns its outcome plus any server
 * parameters it supplied: array{decision: string, params: array<string, mixed>}.
 * The hook may return the bare three-value form (true / false / null, the
 * pre-existing contract, which supplies nothing) or, to supply server
 * parameter values on allow, ['allow' => true|false|null, 'params' => [...]]
 * (contract B.8). Exceptions are treated as deny (logged).
 *
 * @return array{decision: string, params: array<string, mixed>}
 */
function ja_auth_outcome(array $config, string $method, bool $isWrite, string $operation = '', ?string $name = null): array
{
    $hook = $config['auth']['hook'] ?? null;
    if (!is_callable($hook)) {
        return ['decision' => 'missing', 'params' => []];
    }

    $context = [
        'method' => $method,
        'is_write' => $isWrite,
        'server' => $_SERVER,
        'headers' => ja_request_headers(),
        // v3 context fields
        'operation' => $operation,
        'name' => $name,
        'request_id' => ja_current_request_id(),
    ];

    try {
        $result = $hook($context);
    } catch (Throwable $e) {
        ja_log($config, 'auth hook failed', $e->getMessage());
        return ['decision' => 'deny', 'params' => []];
    }

    $params = [];
    if (is_array($result) && array_key_exists('allow', $result)) {
        $params = is_array($result['params'] ?? null) ? $result['params'] : [];
        $result = $result['allow'];
    }

    if ($result === true) {
        return ['decision' => 'allow', 'params' => $params];
    }
    if ($result === null) {
        return ['decision' => 'unauthenticated', 'params' => []];
    }
    return ['decision' => 'deny', 'params' => []];
}

/**
 * v2 hook call: true allows; anything else (including a thrown error) refuses.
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
        $result = $hook($context);
        // The v3 array form carries its decision in `allow`; v2 honours the
        // decision and ignores any supplied parameters.
        if (is_array($result) && array_key_exists('allow', $result)) {
            $result = $result['allow'];
        }
        return (bool) $result;
    } catch (Throwable $e) {
        ja_log($config, 'auth hook failed', $e->getMessage());
        return false;
    }
}

/**
 * The v3 auth gate (contract B.8): reads run without a hook; writes and
 * uploads are refused (403, logged) when no hook is configured. The hook's
 * three-value result maps to allow / 403 forbidden / 401 unauthenticated.
 */
function ja_v3_authorize(array $config, string $operation, ?string $name, ?string $method = null): array
{
    // Reads normally arrive over GET, but a body read arrives over POST
    // (contract B.2.5): the caller passes the real HTTP method so the hook
    // context reports it, while the decision still keys on the operation.
    $method ??= $operation === 'read' ? 'GET' : 'POST';
    $outcome = ja_auth_outcome($config, $method, $operation !== 'read', $operation, $name);
    $decision = $outcome['decision'];
    if ($decision === 'allow') {
        return $outcome['params'];
    }
    if ($decision === 'unauthenticated') {
        throw new JaV3Problem('Unauthenticated', 401, 'unauthenticated');
    }
    if ($decision === 'missing') {
        if ($operation === 'read') {
            return [];
        }
        ja_log($config, 'auth hook is not configured; v3 ' . $operation . ' is refused');
        throw new JaV3Problem('Forbidden', 403, 'forbidden', 'auth hook is not configured');
    }
    throw new JaV3Problem('Forbidden', 403, 'forbidden', 'auth hook denied the request');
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
 * array{0: int, 1: array{code: int, ...}} (v2) or
 * array{0: int, 1: array, 2: string} (custom content type, used by v3).
 * Handlers catch their own expected errors; this catches the leftovers
 * (mainly configuration problems) so nothing but JSON ever leaves the endpoint.
 */
function ja_run_endpoint(callable $handler, string $dir): void
{
    $config = null;
    try {
        $config = ja_load_config($dir);
        $result = $handler($config);
        $status = $result[0];
        $body = $result[1];
        $contentType = $result[2] ?? 'application/json; charset=utf-8';
        $extraHeaders = is_array($result[3] ?? null) ? $result[3] : [];
        ja_send_json($status, $body, $contentType, $extraHeaders);
        return;
    } catch (JaV3Problem $e) {
        ja_log($config, 'v3 refused: ' . $e->errorCode, $e->getMessage());
        ja_send_problem($e->status, ja_v3_error_body($config, $e->title, $e->status, $e->errorCode, $e->getMessage(), $e->step));
        return;
    } catch (JaError $e) {
        ja_log($config, 'refused: ' . $e->clientMessage, $e->logDetail);
        $status = $e->status;
        $body = ja_error_response($config, $e->clientMessage, $e->logDetail);
        ja_send_json($status, $body);
        return;
    } catch (Throwable $e) {
        $detail = get_class($e) . ': ' . $e->getMessage();
        ja_log($config, 'uncaught exception', $detail);
        $status = 500;
        $body = ja_error_response($config, 'server error', $detail);
        ja_send_json($status, $body);
        return;
    }
}
