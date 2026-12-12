<?php

declare(strict_types=1);

require_once __DIR__ . '/http.php';
require_once __DIR__ . '/database.php';
require_once __DIR__ . '/manifest.php';
require_once __DIR__ . '/check_v3.php';

/**
 * Protocol v3 query engine: named queries from the server allowlist, named
 * parameter binding, allowlisted filters, strict paging and RFC 9457 problem
 * details. v2 lives in database.php and is untouched. The contract is
 * specified in docs/backend-contract.md Part B (repository root).
 *
 * Configuration (see config.example.php): every v3 query is declared under
 * `v3.queries.<name>` with `kind` (read|write), `connection` (a key under
 * `hosts`), `sql` (named placeholders; the optional `{filters}` marker for
 * reads), `params` (allowed parameter names), `array_params` (the subset of
 * `params` sent as a JSON array of scalars and expanded per element) and
 * `filters` (allowed filter columns).
 */

/** Canonical filter operators, mapped to fixed SQL fragments. */
const JA_V3_OPERATORS = [
    'eq' => '=',
    'ne' => '<>',
    'lt' => '<',
    'lte' => '<=',
    'gt' => '>',
    'gte' => '>=',
    'like' => 'LIKE',
    'in' => 'IN',
    'notin' => 'NOT IN',
    'between' => 'BETWEEN',
];

const JA_V3_COLUMN_PATTERN = '/^[A-Za-z_][A-Za-z0-9_.]*$/';

/**
 * Entry point for json_adapter.php and the tests: returns
 * array{0: int, 1: array, 2?: string}: an HTTP status, a response body and
 * (for problem details) the content type. Expected refusals are caught here
 * as JaV3Problem and turned into problem details; nothing else escapes.
 *
 * @param array<string, mixed> $query the GET query string (parsed)
 * @param string|null $rawBody the raw POST body
 * @param string|null $contentType the request Content-Type header
 */
function ja_handle_query_v3(array $config, string $method, array $query, ?string $rawBody = null, ?string $contentType = null, ?string $idempotencyKey = null, ?string $requestIdHeader = null): array
{
    // The request id (contract B.8) is resolved once, before anything runs:
    // a valid client id is echoed, anything else generates a fresh one. It
    // rides the response header (ja_send_json), every log line and the auth
    // hook context; bodies never carry it.
    ja_set_request_id(ja_resolve_request_id($requestIdHeader));
    try {
        return ja_v3_with_request_id(ja_run_query_v3($config, $method, $query, $rawBody, $contentType, $idempotencyKey));
    } catch (JaV3Problem $e) {
        ja_log($config, 'v3 refused: ' . $e->errorCode, $e->getMessage());
        return ja_v3_with_request_id([
            $e->status,
            ja_v3_error_body($config, $e->title, $e->status, $e->errorCode, $e->getMessage(), $e->step),
            'application/problem+json; charset=utf-8',
        ]);
    } catch (Throwable $e) {
        $detail = get_class($e) . ': ' . $e->getMessage();
        ja_log($config, 'v3 request failed', $detail);
        return ja_v3_with_request_id([500, ja_v3_error_body($config, 'Server error', 500, 'server_error', $detail), 'application/problem+json; charset=utf-8']);
    } finally {
        // One id per request: the next in-process request resolves its own,
        // and a following v2 request must see none.
        ja_clear_request_id();
    }
}

/**
 * Adds the current request id as the X-Request-Id extra header (contract
 * B.8) so in-process dispatchers see the same header the endpoint sends.
 */
function ja_v3_with_request_id(array $result): array
{
    $requestId = ja_current_request_id();
    if ($requestId !== null) {
        $extra = is_array($result[3] ?? null) ? $result[3] : [];
        $extra['X-Request-Id'] = $requestId;
        $result[3] = $extra;
    }
    return $result;
}

function ja_run_query_v3(array $config, string $method, array $query, ?string $rawBody, ?string $contentType, ?string $idempotencyKey = null): array
{
    $method = strtoupper($method);
    if ($method === 'GET') {
        // Reads ignore the Idempotency-Key header entirely (contract B.2.4).
        return ja_v3_read($config, $query);
    }
    if ($method === 'POST') {
        return ja_v3_write($config, $rawBody, $contentType, $idempotencyKey);
    }
    throw new JaV3Problem('Wrong method', 405, 'wrong_method', "method $method is not supported");
}

/**
 * Resolves a v3 query declaration by name. Returns
 * array{0: string, 1: array, 2: array}: the connection name, its host block
 * and the query definition.
 */
function ja_v3_query_definition(array $config, string $name): array
{
    $queries = is_array($config['v3']['queries'] ?? null) ? $config['v3']['queries'] : [];
    // The shared manifest (contract B.3.2): a name declared in both places
    // is a configuration problem and answers 500 — the adapter never
    // guesses which definition wins. A manifest query resolves exactly
    // like an inline one; a broken manifest leaves inline queries serving
    // and its own names unknown (404 below).
    $manifestQueries = ja_v3_manifest($config)['queries'];
    if (ja_v3_manifest_duplicate($queries, $manifestQueries, $name)) {
        throw new JaV3Problem('Server error', 500, 'server_error', "query $name is declared both inline and in the query manifest");
    }
    $queryDef = $queries[$name] ?? ($manifestQueries[$name] ?? null);
    if (!is_array($queryDef) || !in_array($queryDef['kind'] ?? null, ['read', 'write'], true)) {
        throw new JaV3Problem('Unknown query', 404, 'unknown_query', "query $name is not configured");
    }
    $connection = $queryDef['connection'] ?? null;
    $host = is_string($connection) ? ($config['hosts'][$connection] ?? null) : null;
    if (!is_string($connection) || !is_array($host)) {
        throw new JaV3Problem('Server error', 500, 'server_error', "query $name has no valid connection");
    }
    if (!is_string($queryDef['sql'] ?? null) || $queryDef['sql'] === '') {
        throw new JaV3Problem('Server error', 500, 'server_error', "query $name has no sql");
    }
    return [$connection, $host, $queryDef];
}

/**
 * GET read: name, params JSON, filter JSON, page, size.
 */
function ja_v3_read(array $config, array $query): array
{
    $name = $query['name'] ?? null;
    if (!is_string($name) || $name === '') {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'name is required');
    }

    return ja_v3_run_read($config, $name, static function () use ($config, $query): array {
        // Keyset paging is selected by the presence of `after` (contract
        // B.6): present-but-empty is the first page, a cursor the next one.
        // size validates exactly as in page paging; `page`/`total` beside it
        // are refused by the shared read core.
        $keyset = null;
        if (array_key_exists('after', $query)) {
            $after = $query['after'];
            if (!is_string($after)) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', 'after must be a string');
            }
            $size = null;
            if (array_key_exists('size', $query)) {
                $size = ja_v3_integer($query['size'], 'size');
                if ($size < 1) {
                    throw new JaV3Problem('Bad request', 400, 'bad_request', 'size must be at least 1');
                }
            }
            $keyset = [$after === '' ? null : $after, $size, array_key_exists('total', $query)];
        }
        return [
            ja_v3_parse_params($query['params'] ?? null),
            ja_v3_parse_filters($query['filter'] ?? null),
            ja_v3_paging($config, $query),
            $keyset,
        ];
    }, 'GET');
}

/**
 * One read, shared by the GET read and the body read (contract B.2.5). The
 * kind check and the auth hook run first, exactly as the GET read always has;
 * $parse then produces the client parameters, filters and paging values
 * (from the query string on GET, from the JSON values in a body), and only
 * then are they validated and bound. $method is the HTTP method the read
 * arrived over, reported to the auth hook.
 *
 * @param callable(): array{0: array<string, mixed>, 1: list<mixed>, 2: array{0: int, 1: int, 2: bool}|null, 3?: array{0: ?string, 1: ?int, 2: bool}|null} $parse
 */
function ja_v3_run_read(array $config, string $name, callable $parse, string $method = 'GET'): array
{
    // The configured kind decides the operation; a mismatch is 405 before auth.
    [, $host, $queryDef] = ja_v3_query_definition($config, $name);
    if ($queryDef['kind'] !== 'read') {
        throw new JaV3Problem('Wrong method', 405, 'wrong_method', "query $name is a write");
    }

    $serverParams = ja_v3_authorize($config, 'read', $name, $method);

    [$params, $filters, $paging, $keyset] = $parse() + [null, null, null, null];

    // Keyset paging (contract B.6) is selected by the presence of `after`;
    // it never mixes with page paging or a total. The exclusivity refusals
    // run before parameter validation, like every other read refusal.
    if ($keyset !== null) {
        if ($paging !== null) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'after cannot be combined with page');
        }
        if ($keyset[2]) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'after cannot be combined with total');
        }
        if (!array_key_exists('keyset', $queryDef)) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', "query $name does not declare a keyset");
        }
    }

    [$sql, $bindings] = ja_v3_bind_params($config, $queryDef, $params, $serverParams);
    [$sql, $filterBindings] = ja_v3_build_filters($config, $queryDef, $sql, $filters);
    $bindings = array_merge($bindings, $filterBindings);
    $timeout = ja_v3_query_timeout($config, $queryDef);

    $pdo = ja_open_database($host);
    if ($keyset !== null) {
        return ja_v3_run_keyset($config, $pdo, $sql, $bindings, $queryDef, $keyset[0], $keyset[1], $timeout);
    }
    if ($paging === null) {
        $statement = ja_v3_prepare($pdo, $sql, $timeout);
        ja_v3_execute($statement, $bindings, $timeout);
        $data = $statement->fetchAll(PDO::FETCH_ASSOC);
        // pgsql SET LOCAL opened a transaction to take effect (B.3.1); end
        // it here so the connection is never left in a transaction.
        if ($pdo->inTransaction()) {
            $pdo->commit();
        }
        return [200, ['data' => $data]];
    }

    [$page, $size, $wantTotal] = $paging;
    return ja_v3_run_paged($pdo, $sql, $bindings, $page, $size, $wantTotal, $timeout);
}

/**
 * POST body read (contract B.2.5): `{ "read": { name, params?, filter?,
 * page?, size?, total? } }` with real JSON types. Answers exactly what the
 * same read answers over GET. A write query named here is 405 wrong_method,
 * the way a write called with GET is refused.
 *
 * @param mixed $read the decoded `read` value (must be a JSON object)
 */
function ja_v3_body_read(array $config, mixed $read): array
{
    if (!is_array($read) || (array_is_list($read) && $read !== [])) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'read must be a JSON object');
    }
    $name = $read['name'] ?? null;
    if (!is_string($name) || $name === '') {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'name is required');
    }

    return ja_v3_run_read($config, $name, static function () use ($config, $read): array {
        foreach ($read as $key => $_) {
            if (!in_array($key, ['name', 'params', 'filter', 'page', 'size', 'total', 'after'], true)) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', "unknown read field: $key");
            }
        }
        $params = [];
        if (array_key_exists('params', $read)) {
            $params = $read['params'];
            if (!is_array($params) || (array_is_list($params) && $params !== [])) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', 'params must be a JSON object');
            }
        }
        $filters = [];
        if (array_key_exists('filter', $read)) {
            $filters = $read['filter'];
            if (!is_array($filters) || !array_is_list($filters)) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', 'filter must be a JSON array');
            }
        }
        // Paging keeps its real JSON types (contract B.2.5): page/size are
        // numbers and total is a boolean; the GET string forms are refused,
        // never guessed. Without page, size/total are ignored exactly as on
        // GET — including their types — because no paging is validated.
        $paging = null;
        if (array_key_exists('page', $read)) {
            $page = $read['page'];
            if (!is_int($page)) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', 'page must be an integer');
            }
            if ($page < 1) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', 'page must be at least 1');
            }
            $size = null;
            if (array_key_exists('size', $read)) {
                $size = $read['size'];
                if (!is_int($size)) {
                    throw new JaV3Problem('Bad request', 400, 'bad_request', 'size must be an integer');
                }
                if ($size < 1) {
                    throw new JaV3Problem('Bad request', 400, 'bad_request', 'size must be at least 1');
                }
            }
            $wantTotal = true;
            if (array_key_exists('total', $read)) {
                if (!is_bool($read['total'])) {
                    throw new JaV3Problem('Bad request', 400, 'bad_request', 'total must be a JSON boolean');
                }
                $wantTotal = $read['total'];
            }
            // ja_v3_paging applies the configured default/clamps over this
            // shape; feeding it the validated values keeps one rule.
            $query = ['page' => $page];
            if ($size !== null) {
                $query['size'] = $size;
            }
            $query['total'] = $wantTotal ? 'true' : 'false';
            $paging = ja_v3_paging($config, $query);
        }
        // Keyset paging (contract B.2.5/B.6): `after` is null (first page) or
        // a cursor string; anything else is refused, never guessed. size
        // keeps its JSON type here exactly as without page; the shared core
        // refuses page/total beside it.
        $keyset = null;
        if (array_key_exists('after', $read)) {
            $after = $read['after'];
            if ($after !== null && !is_string($after)) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', 'after must be a string or null');
            }
            $keysetSize = null;
            if (array_key_exists('size', $read)) {
                $keysetSize = $read['size'];
                if (!is_int($keysetSize)) {
                    throw new JaV3Problem('Bad request', 400, 'bad_request', 'size must be an integer');
                }
                if ($keysetSize < 1) {
                    throw new JaV3Problem('Bad request', 400, 'bad_request', 'size must be at least 1');
                }
            }
            $keyset = [$after, $keysetSize, array_key_exists('total', $read)];
        }
        return [$params, $filters, $paging, $keyset];
    }, 'POST');
}

/**
 * POST batch read (contract B.2.6): `{ "reads": [ entry, ... ] }`, 1 to 20
 * entries. Entries are independent — each is authorized, validated and run
 * on its own, in order, with no transaction across entries — and the response
 * is 200 `{ "results": [ { "status": n, "body": ... }, ... ] }`. Only a
 * malformed envelope (not an array, 0 or more than 20 entries, an entry that
 * is not an object) is a 400 for the whole request.
 *
 * @param mixed $reads the decoded `reads` value
 */
function ja_v3_batch_reads(array $config, mixed $reads): array
{
    if (!is_array($reads) || !array_is_list($reads)) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'reads must be a JSON array');
    }
    if (count($reads) < 1 || count($reads) > 20) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'reads must hold 1 to 20 entries');
    }
    foreach ($reads as $entry) {
        if (!is_array($entry) || (array_is_list($entry) && $entry !== [])) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'each reads entry must be a JSON object');
        }
    }

    $results = [];
    foreach ($reads as $entry) {
        try {
            [$status, $body] = ja_v3_body_read($config, $entry);
        } catch (JaV3Problem $e) {
            ja_log($config, 'v3 batch-read entry refused: ' . $e->errorCode, $e->getMessage());
            $status = $e->status;
            $body = ja_v3_error_body($config, $e->title, $e->status, $e->errorCode, $e->getMessage(), $e->step);
        } catch (Throwable $e) {
            $detail = get_class($e) . ': ' . $e->getMessage();
            ja_log($config, 'v3 batch-read entry failed', $detail);
            $status = 500;
            $body = ja_v3_error_body($config, 'Server error', 500, 'server_error', $detail);
        }
        $results[] = ['status' => $status, 'body' => $body];
    }
    return [200, ['results' => $results]];
}

/**
 * POST write: JSON body {name, params}, or {batch: [step, ...]} for a batch
 * (contract B.2.3). No client filters.
 */
function ja_v3_write(array $config, ?string $rawBody, ?string $contentType, ?string $idempotencyKey = null): array
{
    // Classify the body shape first (contract B.2.5): a body carries exactly
    // one of `read`, `reads`, `batch`, or the single-write `name`. The read
    // shapes are dispatched before the write gates below, so a read ignores
    // the Idempotency-Key entirely (even a malformed one), exactly like a
    // GET read. The write path keeps its historical order untouched: key
    // shape, then content type, then the decoded body.
    $body = json_decode((string) $rawBody, true);
    $isReadShape = is_array($body) && !(array_is_list($body) && $body !== [])
        && (array_key_exists('read', $body) || array_key_exists('reads', $body));
    if ($isReadShape) {
        if (!ja_v3_is_json_content_type($contentType)) {
            throw new JaV3Problem('Unsupported type', 415, 'unsupported_type', 'Content-Type must be application/json');
        }
        $shapes = 0;
        foreach (['read', 'reads', 'batch', 'name'] as $shape) {
            if (array_key_exists($shape, $body)) {
                $shapes++;
            }
        }
        if ($shapes !== 1) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'a body must carry exactly one of read, reads, batch, or name');
        }
        if (array_key_exists('uploads', $body)) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'uploads applies to writes only');
        }
        if (array_key_exists('read', $body)) {
            return ja_v3_body_read($config, $body['read']);
        }
        return ja_v3_batch_reads($config, $body['reads']);
    }

    // A malformed key is refused before anything runs (contract B.2.4).
    if ($idempotencyKey !== null && !ja_v3_idempotency_key_valid($idempotencyKey)) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'Idempotency-Key must be 1 to 128 visible ASCII characters');
    }
    if (!ja_v3_is_json_content_type($contentType)) {
        throw new JaV3Problem('Unsupported type', 415, 'unsupported_type', 'Content-Type must be application/json');
    }
    if (!is_array($body) || (array_is_list($body) && $body !== [])) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'request body is not a JSON object');
    }
    // The write shapes keep their exclusivity (contract B.2.5): a `batch` or
    // single write beside a read shape was dispatched above; a body with no
    // shape at all is refused here, where the name check used to catch it.
    $hasWriteShape = array_key_exists('batch', $body) || array_key_exists('name', $body);
    if (!$hasWriteShape) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'a body must carry exactly one of read, reads, batch, or name');
    }

    // Upload claiming (contract B.9): the shape is checked before auth, like
    // the rest of the body; anything but null/absent means the caller asked
    // to claim files. Table resolution happens once the write's connection
    // is known, below and in the batch path.
    $uploadsClaim = null;
    if (array_key_exists('uploads', $body)) {
        $uploadsClaim = ja_v3_parse_uploads_claim($body['uploads']);
    }

    if (array_key_exists('batch', $body)) {
        if (array_key_exists('name', $body) || array_key_exists('params', $body)) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'a batch body must not also carry name or params');
        }
        return ja_v3_batch_write($config, $body['batch'], $idempotencyKey, $uploadsClaim);
    }

    $name = $body['name'] ?? null;
    if (!is_string($name) || $name === '') {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'name is required');
    }

    [$connection, $host, $queryDef] = ja_v3_query_definition($config, $name);
    if ($queryDef['kind'] !== 'write') {
        throw new JaV3Problem('Wrong method', 405, 'wrong_method', "query $name is a read");
    }
    if (str_contains((string) $queryDef['sql'], '{filters}')) {
        // Writes take no client filters; the marker would reach the database
        // as literal text. Refuse it as the configuration error it is.
        throw new JaV3Problem('Server error', 500, 'server_error', "write query $name must not contain a {filters} marker");
    }

    $serverParams = ja_v3_authorize($config, 'write', $name);

    $params = $body['params'] ?? [];
    if (!is_array($params) || (array_is_list($params) && $params !== [])) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'params must be a JSON object');
    }

    [$sql, $bindings] = ja_v3_bind_params($config, $queryDef, $params, $serverParams);
    $pdo = ja_open_database($host);

    // Upload claiming (contract B.9): resolved after auth and parameter
    // validation, before anything runs — absent tracking or tracking on
    // another connection refuses the request (400 bad_request).
    $uploadsTable = null;
    if ($uploadsClaim !== null) {
        $uploadsTable = ja_v3_uploads_table_for($config, $connection);
    }

    $timeout = ja_v3_query_timeout($config, $queryDef);
    if ($idempotencyKey === null && $uploadsTable === null) {
        $statement = ja_v3_prepare($pdo, $sql, $timeout);
        ja_v3_execute($statement, $bindings, $timeout);
        $result = ja_v3_write_result($pdo, $statement, $sql);
        if ($pdo->inTransaction()) {
            $pdo->commit();
        }
        return [200, $result];
    }

    if ($idempotencyKey === null) {
        // Claiming write without a key: still transactional, so the write
        // and its claims commit or roll back together (contract B.9).
        return ja_v3_claiming_execute($pdo, $uploadsTable, $uploadsClaim, static function () use ($pdo, $sql, $bindings, $timeout): array {
            $statement = ja_v3_prepare($pdo, $sql, $timeout);
            ja_v3_execute($statement, $bindings, $timeout);
            return ja_v3_write_result($pdo, $statement, $sql);
        });
    }

    // Keyed write (contract B.2.4): auth and validation already ran above, so
    // a replay reaches here only for an allowed caller. The key row and the
    // write commit or roll back together on this connection.
    $table = ja_v3_idempotency_table($host);
    $fingerprintStep = [
        'name' => $name,
        'params' => $params,
        'server' => ja_v3_bound_server_values($queryDef, $serverParams),
    ];
    if ($uploadsClaim !== null) {
        // The fingerprint covers `uploads`, so the same key with different
        // paths is a mismatch and a replay never claims twice (B.9).
        $fingerprintStep['uploads'] = $uploadsClaim;
    }
    $fingerprint = ja_v3_fingerprint([$fingerprintStep]);
    return ja_v3_idempotent_execute(
        $pdo,
        $table,
        $idempotencyKey,
        $fingerprint,
        static function () use ($pdo, $uploadsTable, $uploadsClaim, $sql, $bindings, $timeout): array {
            $statement = ja_v3_prepare($pdo, $sql, $timeout);
            ja_v3_execute($statement, $bindings, $timeout);
            $body = ja_v3_write_result($pdo, $statement, $sql);
            if ($uploadsTable !== null) {
                ja_v3_claim_uploads($pdo, $uploadsTable, $uploadsClaim);
            }
            return $body;
        },
    );
}

/**
 * The write result of one executed statement: the affected count plus the
 * insert id when the driver reports one. Shared by single writes and batches.
 *
 * PDO's lastInsertId() is connection-scoped: it still holds an earlier
 * statement's id after a statement that inserted nothing (an UPDATE after an
 * INSERT, or on a pooled connection), so it is read only for INSERT/REPLACE
 * statements (contract B.2.2/B.2.3). A single-write INSERT keeps reporting its
 * insertId exactly as before.
 *
 * @return array{affected: int, insertId?: int|string}
 */
function ja_v3_write_result(PDO $pdo, PDOStatement $statement, ?string $sql = null): array
{
    $data = ['affected' => $statement->rowCount()];
    if ($sql !== null && (ja_v3_sql_first_keyword($sql) === 'insert' || ja_v3_sql_first_keyword($sql) === 'replace')) {
        $insertId = $pdo->lastInsertId();
        if ($insertId !== '' && $insertId !== '0') {
            $data['insertId'] = ctype_digit($insertId) && strlen($insertId) <= 18 ? (int) $insertId : $insertId;
        }
    }
    return $data;
}

/**
 * The first SQL keyword of a statement, lowercased, after leading whitespace
 * and comments (`--` line comments, `#` line comments and C-style block
 * comments). Returns '' when no keyword is found. Used to tell inserts from
 * other writes for the batch insert-id rule (contract B.2.3).
 */
function ja_v3_sql_first_keyword(string $sql): string
{
    $length = strlen($sql);
    $i = 0;
    while ($i < $length) {
        $ch = $sql[$i];
        if ($ch === ' ' || $ch === "\t" || $ch === "\n" || $ch === "\r" || $ch === "\f" || $ch === "\v") {
            $i++;
            continue;
        }
        if ($ch === '-' && $i + 1 < $length && $sql[$i + 1] === '-') {
            $i += 2;
            while ($i < $length && $sql[$i] !== "\n") {
                $i++;
            }
            continue;
        }
        if ($ch === '#') {
            $i++;
            while ($i < $length && $sql[$i] !== "\n") {
                $i++;
            }
            continue;
        }
        if ($ch === '/' && $i + 1 < $length && $sql[$i + 1] === '*') {
            $end = strpos($sql, '*/', $i + 2);
            if ($end === false) {
                return '';
            }
            $i = $end + 2;
            continue;
        }
        break;
    }
    $start = $i;
    while ($i < $length && (($sql[$i] >= 'a' && $sql[$i] <= 'z') || ($sql[$i] >= 'A' && $sql[$i] <= 'Z') || $sql[$i] === '_')) {
        $i++;
    }
    return strtolower(substr($sql, $start, $i - $start));
}

/**
 * POST batch write (contract B.2.3): 1 to 50 write steps in one database
 * transaction, all or nothing. The auth hook runs for every step and every
 * step's parameters are validated before the transaction starts; then the
 * steps run in order on one connection. Any database error, a failed
 * `expect.affected`, or a missing referenced insert id rolls the whole batch
 * back and is refused with the failing step index.
 *
 * @param mixed $batch the decoded `batch` value (must be a list of steps)
 * @return array{0: int, 1: array{results: list<array{affected: int, insertId?: int|string}>}}
 */
function ja_v3_batch_write(array $config, mixed $batch, ?string $idempotencyKey = null, ?array $uploadsClaim = null): array
{
    if (!is_array($batch) || !array_is_list($batch)) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'batch must be a JSON array');
    }
    if (count($batch) < 1 || count($batch) > 50) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'batch must hold 1 to 50 steps');
    }

    // Phase 1 (before any statement runs): resolve and validate every step,
    // authorize it, and bind its parameters. A $insertId reference is recorded
    // in place of the bound value and substituted at execution time, once the
    // referenced step has reported its insert id. Refusals carry the step index.
    $prepared = [];
    $connection = null;
    $host = null;
    foreach ($batch as $index => $step) {
        try {
            if (!is_array($step) || (array_is_list($step) && $step !== [])) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', 'batch step must be a JSON object');
            }
            $name = $step['name'] ?? null;
            if (!is_string($name) || $name === '') {
                throw new JaV3Problem('Bad request', 400, 'bad_request', 'name is required');
            }
            [$stepConnection, $stepHost, $queryDef] = ja_v3_query_definition($config, $name);
            if ($queryDef['kind'] !== 'write') {
                throw new JaV3Problem('Bad request', 400, 'bad_request', "query $name is a read");
            }
            if (str_contains((string) $queryDef['sql'], '{filters}')) {
                throw new JaV3Problem('Server error', 500, 'server_error', "write query $name must not contain a {filters} marker");
            }
            if ($connection === null) {
                $connection = $stepConnection;
                $host = $stepHost;
            } elseif ($stepConnection !== $connection) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', 'all batch steps must use the same connection');
            }

            $serverParams = ja_v3_authorize($config, 'write', $name);

            $params = $step['params'] ?? [];
            if (!is_array($params) || (array_is_list($params) && $params !== [])) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', 'params must be a JSON object');
            }

            $expect = null;
            if (array_key_exists('expect', $step)) {
                $expectValue = $step['expect'];
                if (!is_array($expectValue) || (array_is_list($expectValue) && $expectValue !== []) || !array_key_exists('affected', $expectValue)) {
                    throw new JaV3Problem('Bad request', 400, 'bad_request', 'expect must be an object with affected');
                }
                foreach ($expectValue as $expectKey => $_) {
                    if ($expectKey !== 'affected') {
                        throw new JaV3Problem('Bad request', 400, 'bad_request', "unknown expect field: $expectKey");
                    }
                }
                $expect = $expectValue['affected'];
                if (!is_int($expect) || $expect < 0) {
                    throw new JaV3Problem('Bad request', 400, 'bad_request', 'expect.affected must be a non-negative integer');
                }
            }

            // Extract $insertId references from the scalar params first: the
            // reference object is the only object allowed as a value, and it
            // may only name an earlier step. The placeholder value bound now is
            // replaced with the referenced insert id at execution time.
            $references = [];
            $refParams = $params;
            foreach ($params as $paramName => $value) {
                if (is_array($value) && !array_is_list($value)) {
                    $refIndex = ja_v3_insert_ref_index($value);
                    if ($refIndex === null) {
                        throw new JaV3Problem('Bad request', 400, 'bad_request', "parameter $paramName is not a valid \$insertId reference");
                    }
                    if ($refIndex >= $index) {
                        throw new JaV3Problem('Bad request', 400, 'bad_request', "parameter $paramName references step $refIndex, which is not earlier");
                    }
                    $references[$paramName] = $refIndex;
                    $refParams[$paramName] = 0;
                }
            }

            [$sql, $bindings] = ja_v3_bind_params($config, $queryDef, $refParams, $serverParams);

            // A reference for an array parameter cannot be expanded ahead of
            // execution; refuse it before anything runs.
            $arrayDeclared = is_array($queryDef['array_params'] ?? null) ? $queryDef['array_params'] : [];
            foreach ($references as $paramName => $refIndex) {
                if (in_array($paramName, $arrayDeclared, true)) {
                    throw new JaV3Problem('Bad request', 400, 'bad_request', "parameter $paramName is an array parameter and cannot carry a \$insertId reference");
                }
            }

            $prepared[] = [
                'sql' => $sql,
                'bindings' => $bindings,
                'timeout' => ja_v3_query_timeout($config, $queryDef),
                'references' => $references,
                'expect' => $expect,
                // Fingerprint input only (contract B.2.4): the client's own
                // step shape, with $insertId references as sent. An absent
                // expect and an explicit expect of null fingerprint alike.
                'fingerprintStep' => [
                    'name' => $name,
                    'params' => $params,
                    'expect' => is_array($step['expect'] ?? null) ? $step['expect'] : null,
                    'server' => ja_v3_bound_server_values($queryDef, $serverParams),
                ],
                // Whether the client declared an expectation at all, for the
                // canonical fingerprint (see ja_v3_fingerprint_steps).
                'hasExpect' => array_key_exists('expect', $step),
            ];
        } catch (JaV3Problem $e) {
            throw new JaV3Problem($e->title, $e->status, $e->errorCode, $e->getMessage(), $index);
        }
    }

    // Upload claiming (contract B.9): resolved for the batch's shared
    // connection before anything runs.
    $uploadsTable = null;
    if ($uploadsClaim !== null) {
        $uploadsTable = ja_v3_uploads_table_for($config, $connection);
    }

    // Phase 2: one transaction on the shared connection. Every failure rolls
    // back; the transaction never stays open. A keyed batch inserts its key
    // row inside this same transaction (contract B.2.4).
    $idempotencyTable = null;
    $fingerprint = null;
    if ($idempotencyKey !== null) {
        $idempotencyTable = ja_v3_idempotency_table($host);
        $steps = ja_v3_fingerprint_steps($prepared);
        if ($uploadsClaim !== null) {
            $steps[] = ['uploads' => $uploadsClaim];
        }
        $fingerprint = ja_v3_fingerprint($steps);
    }
    $pdo = ja_open_database($host);
    $results = [];
    $inTransaction = false;
    try {
        try {
            $pdo->beginTransaction();
            $inTransaction = true;
        } catch (PDOException $e) {
            throw new JaV3Problem('Server error', 500, 'server_error', 'database error: ' . $e->getMessage());
        }
        if ($idempotencyKey !== null) {
            // First touch of the key inside the batch transaction. A duplicate
            // rolls back and is resolved by lookup (contract B.2.4), never by
            // driver error codes alone.
            try {
                ja_v3_idempotency_insert($pdo, $idempotencyTable, $idempotencyKey, $fingerprint);
            } catch (Throwable $insertFailure) {
                ja_v3_idempotency_rollback($pdo);
                $inTransaction = false;
                if (ja_v3_idempotency_is_replay($pdo, $idempotencyTable, $idempotencyKey, $fingerprint, $replayBody)) {
                    return [200, $replayBody, 'application/json; charset=utf-8', ['Idempotency-Replayed' => 'true']];
                }
                throw ja_v3_idempotency_conflict($pdo, $idempotencyTable, $idempotencyKey, $fingerprint, $insertFailure);
            }
        }
        foreach ($prepared as $index => $step) {
            try {
                $bindings = $step['bindings'];
                foreach ($step['references'] as $paramName => $refIndex) {
                    $referenced = $results[$refIndex] ?? null;
                    if ($referenced === null || !array_key_exists('insertId', $referenced)) {
                        throw new JaV3Problem('Batch failed', 409, 'batch_failed', "parameter $paramName references step $refIndex, which reported no insert id", $index);
                    }
                    $bindings[$paramName] = $results[$refIndex]['insertId'];
                }
                $statement = ja_v3_prepare($pdo, $step['sql'], $step['timeout'] ?? null);
                ja_v3_execute($statement, $bindings, $step['timeout'] ?? null);
                $result = ja_v3_write_result($pdo, $statement, $step['sql']);
            } catch (JaV3Problem $e) {
                throw new JaV3Problem($e->title, $e->status, $e->errorCode, $e->getMessage(), $e->step ?? $index);
            }
            if ($step['expect'] !== null && $result['affected'] !== $step['expect']) {
                throw new JaV3Problem('Batch failed', 409, 'batch_failed', "step $index affected {$result['affected']} rows, expected {$step['expect']}", $index);
            }
            $results[] = $result;
        }
        if ($uploadsTable !== null) {
            ja_v3_claim_uploads($pdo, $uploadsTable, $uploadsClaim);
        }
        if ($idempotencyKey !== null) {
            ja_v3_idempotency_store($pdo, $idempotencyTable, $idempotencyKey, ['results' => $results]);
        }
        try {
            $pdo->commit();
            $inTransaction = false;
        } catch (PDOException $e) {
            throw new JaV3Problem('Server error', 500, 'server_error', 'database error: ' . $e->getMessage());
        }
    } catch (Throwable $e) {
        if ($inTransaction && $pdo->inTransaction()) {
            try {
                $pdo->rollBack();
            } catch (Throwable) {
                // Nothing sensible remains: the connection is discarded.
            }
        }
        if ($e instanceof JaV3Problem) {
            // A timed-out step (contract B.3.1) keeps its 504 code and its
            // step index through the rollback, like every other failure.
            if ($e->errorCode === 'timeout' && $e->step === null && $results !== []) {
                $e = new JaV3Problem($e->title, $e->status, $e->errorCode, $e->getMessage(), $e->step ?? count($results));
            }
            // A database failure mid-batch keeps the step index like every
            // other batch failure; a begin/commit failure has no step.
            if ($e->errorCode === 'server_error' && $e->step === null && $results !== []) {
                $e = new JaV3Problem($e->title, $e->status, $e->errorCode, $e->getMessage(), count($results));
            }
            throw $e;
        }
        throw new JaV3Problem('Server error', 500, 'server_error', get_class($e) . ': ' . $e->getMessage(), count($results) < count($prepared) ? count($results) : null);
    }

    return [200, ['results' => $results]];
}

/**
 * Idempotency keys (contract B.2.4): 1 to 128 visible ASCII characters
 * (bytes 0x21-0x7E). Anything else is refused before anything runs.
 */
function ja_v3_idempotency_key_valid(string $key): bool
{
    return preg_match('/^[!-~]{1,128}$/', $key) === 1;
}

/**
 * The configured idempotency table of a connection (host block): the site
 * creates it and names it as `idempotency_table`. No table configured means
 * a keyed request is refused (400) before the write runs; a name that is not
 * a plain or schema-qualified identifier is a configuration error (500).
 */
function ja_v3_idempotency_table(array $host): string
{
    $table = $host['idempotency_table'] ?? null;
    if ($table === null || $table === '') {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'Idempotency-Key sent but no idempotency table is configured for this connection');
    }
    if (!is_string($table) || preg_match('/^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$/', $table) !== 1) {
        throw new JaV3Problem('Server error', 500, 'server_error', 'configured idempotency table name is not a valid identifier');
    }
    return $table;
}

/**
 * The server parameter values actually bound for one query, in declaration
 * order. The fingerprint covers them so one user can never replay another
 * user's stored response (contract B.2.4).
 */
function ja_v3_bound_server_values(array $queryDef, array $serverParams): array
{
    $values = [];
    $declared = is_array($queryDef['server_params'] ?? null) ? $queryDef['server_params'] : [];
    foreach ($declared as $name) {
        if (is_string($name) && array_key_exists($name, $serverParams)) {
            $values[$name] = $serverParams[$name];
        }
    }
    return $values;
}

/**
 * The fingerprint steps for a batch: the client's own step shapes, with an
 * absent `expect` (and an explicit `expect: null`) both canonicalized as
 * absent. Prepared steps carry 'hasExpect' from phase 1.
 */
function ja_v3_fingerprint_steps(array $prepared): array
{
    $steps = [];
    foreach ($prepared as $step) {
        $fingerprintStep = $step['fingerprintStep'];
        $fingerprintStep['expect'] = ($step['hasExpect'] ?? false)
            ? (is_array($fingerprintStep['expect'] ?? null) ? $fingerprintStep['expect'] : null)
            : null;
        $steps[] = $fingerprintStep;
    }
    return $steps;
}

/**
 * The opaque request fingerprint: a hash of the canonical JSON of the query
 * name(s), client parameter values, expectations and bound server values, in
 * order. Adapter-defined and opaque (contract B.2.4).
 */
function ja_v3_fingerprint(array $steps): string
{
    $canonical = ja_v3_canonicalize($steps);
    $json = json_encode($canonical, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
    return hash('sha256', $json === false ? '' : $json);
}

function ja_v3_canonicalize(mixed $value): mixed
{
    if (!is_array($value)) {
        return $value;
    }
    if (array_is_list($value)) {
        return array_map('ja_v3_canonicalize', $value);
    }
    ksort($value, SORT_STRING);
    $out = [];
    foreach ($value as $key => $item) {
        $out[(string) $key] = ja_v3_canonicalize($item);
    }
    return $out;
}

/**
 * The `uploads` field of a v3 write/batch body (contract B.9): 1 to 50
 * non-empty string paths, duplicates collapsed (claiming the same path twice
 * in one request is one claim). An explicit null is treated as absent; any
 * other shape is 400 bad_request before anything runs.
 *
 * @return list<string>|null
 */
function ja_v3_parse_uploads_claim(mixed $value): ?array
{
    if ($value === null) {
        return null;
    }
    if (!is_array($value) || !array_is_list($value) || $value === [] || count($value) > 50) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'uploads must hold 1 to 50 paths');
    }
    $paths = [];
    foreach ($value as $path) {
        if (!is_string($path) || $path === '') {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'uploads entries must be non-empty strings');
        }
        if (!in_array($path, $paths, true)) {
            $paths[] = $path;
        }
    }
    return $paths;
}

/**
 * The configured upload tracking table for a write on $connection (contract
 * B.9): the tracking configuration (`uploads.tracking`) names exactly one
 * connection and its table. No tracking configured, or tracking on another
 * connection, refuses the claim with 400 bad_request; a table name that is
 * not a plain or schema-qualified identifier is a configuration error (500),
 * like the idempotency table.
 */
function ja_v3_uploads_table_for(array $config, string $connection): string
{
    $tracking = ja_v3_upload_tracking($config);
    if ($tracking === null || $tracking['connection'] !== $connection) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'uploads sent but upload tracking is not configured for this connection');
    }
    return $tracking['table'];
}

/**
 * The upload tracking configuration, or null when tracking is not configured
 * (contract B.9): `uploads.tracking` with `connection`, `table` and the
 * optional `ttl_hours` (default 24). A table name that is not a valid
 * identifier is a configuration error (500) here, so the upload recorder,
 * the claim path and the config check share one ruling; a non-positive or
 * non-numeric ttl falls back to the default (the check reports it).
 *
 * @return array{connection: string, table: string, ttl_hours: int}|null
 */
function ja_v3_upload_tracking(array $config): ?array
{
    $uploads = is_array($config['uploads'] ?? null) ? $config['uploads'] : [];
    $tracking = is_array($uploads['tracking'] ?? null) ? $uploads['tracking'] : null;
    if ($tracking === null) {
        return null;
    }
    $connection = $tracking['connection'] ?? null;
    $table = $tracking['table'] ?? null;
    if (!is_string($connection) || $connection === '' || !is_string($table) || $table === '') {
        return null;
    }
    if (preg_match('/^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$/', $table) !== 1) {
        throw new JaV3Problem('Server error', 500, 'server_error', 'configured uploads tracking table name is not a valid identifier');
    }
    $ttl = $tracking['ttl_hours'] ?? 24;
    $ttlHours = is_numeric($ttl) && (float) $ttl > 0 ? max(1, (int) round((float) $ttl)) : 24;
    return ['connection' => $connection, 'table' => $table, 'ttl_hours' => $ttlHours];
}

/**
 * Marks the named rows claimed inside the caller's transaction (contract
 * B.9). One UPDATE over the deduplicated paths must affect exactly as many
 * rows as there are paths: an unknown or already-claimed path affects fewer,
 * so the caller rolls back and answers 409 upload_unclaimed. A database
 * error (missing table, broken connection) answers 500 server_error.
 *
 * @param list<string> $paths
 */
function ja_v3_claim_uploads(PDO $pdo, string $table, array $paths): void
{
    $placeholders = [];
    $bindings = [];
    foreach ($paths as $index => $path) {
        $name = 'ja_upload_' . $index;
        $placeholders[] = ':' . $name;
        $bindings[$name] = $path;
    }
    try {
        $statement = $pdo->prepare(
            "UPDATE $table SET claimed = 1 WHERE claimed = 0 AND path IN (" . implode(', ', $placeholders) . ')'
        );
    } catch (PDOException $e) {
        throw new JaV3Problem('Server error', 500, 'server_error', 'database error: ' . $e->getMessage());
    }
    ja_v3_execute($statement, $bindings);
    if ($statement->rowCount() !== count($paths)) {
        throw new JaV3Problem('Upload not claimable', 409, 'upload_unclaimed', 'an uploads path is unknown or already claimed');
    }
}

/**
 * Runs one claiming single write in a transaction (contract B.9): the write
 * and its claims commit or roll back together. Any failure rolls back; a
 * claim failure keeps its 409 upload_unclaimed (or 500) problem.
 *
 * @param callable(): array $run the write, returning its success body
 * @param list<string> $paths
 * @return array{0: int, 1: array}
 */
function ja_v3_claiming_execute(PDO $pdo, string $table, array $paths, callable $run): array
{
    $inTransaction = false;
    try {
        try {
            $pdo->beginTransaction();
            $inTransaction = true;
        } catch (PDOException $e) {
            throw new JaV3Problem('Server error', 500, 'server_error', 'database error: ' . $e->getMessage());
        }
        $body = $run();
        ja_v3_claim_uploads($pdo, $table, $paths);
        try {
            $pdo->commit();
            $inTransaction = false;
        } catch (PDOException $e) {
            throw new JaV3Problem('Server error', 500, 'server_error', 'database error: ' . $e->getMessage());
        }
        return [200, $body];
    } catch (Throwable $e) {
        if ($inTransaction && $pdo->inTransaction()) {
            try {
                $pdo->rollBack();
            } catch (Throwable) {
                // Nothing sensible remains: the connection is discarded.
            }
        }
        if ($e instanceof JaV3Problem) {
            throw $e;
        }
        throw new JaV3Problem('Server error', 500, 'server_error', get_class($e) . ': ' . $e->getMessage());
    }
}

function ja_v3_idempotency_insert(PDO $pdo, string $table, string $key, string $fingerprint): void
{
    $statement = $pdo->prepare(
        "INSERT INTO $table (idempotency_key, fingerprint, response_body, created_at)"
        . ' VALUES (:ja_key, :ja_fingerprint, NULL, :ja_created_at)'
    );
    $statement->bindValue(':ja_key', $key, PDO::PARAM_STR);
    $statement->bindValue(':ja_fingerprint', $fingerprint, PDO::PARAM_STR);
    $statement->bindValue(':ja_created_at', gmdate('Y-m-d H:i:s'), PDO::PARAM_STR);
    $statement->execute();
}

function ja_v3_idempotency_store(PDO $pdo, string $table, string $key, array $body): void
{
    $statement = $pdo->prepare("UPDATE $table SET response_body = :ja_body WHERE idempotency_key = :ja_key");
    $statement->bindValue(':ja_body', json_encode($body, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE), PDO::PARAM_STR);
    $statement->bindValue(':ja_key', $key, PDO::PARAM_STR);
    $statement->execute();
}

/**
 * Reads the stored row for a key, or null when there is none. A lookup
 * failure is the original error's sibling: if the table itself is broken
 * the caller answers the original failure.
 *
 * @return array{fingerprint: string, response_body: string|null}|null
 */
function ja_v3_idempotency_lookup(PDO $pdo, string $table, string $key): ?array
{
    $statement = $pdo->prepare("SELECT fingerprint, response_body FROM $table WHERE idempotency_key = :ja_key");
    $statement->bindValue(':ja_key', $key, PDO::PARAM_STR);
    $statement->execute();
    $row = $statement->fetch(PDO::FETCH_ASSOC);
    if (!is_array($row)) {
        return null;
    }
    return [
        'fingerprint' => (string) ($row['fingerprint'] ?? ''),
        'response_body' => isset($row['response_body']) && is_string($row['response_body']) ? $row['response_body'] : null,
    ];
}

function ja_v3_idempotency_rollback(PDO $pdo): void
{
    if ($pdo->inTransaction()) {
        try {
            $pdo->rollBack();
        } catch (Throwable) {
            // The connection is discarded; there is nothing sensible left.
        }
    }
}

/**
 * The stored success body for a completed key row with the same
 * fingerprint, or null when the row is absent, belongs to another request,
 * or is still running. Used after a failed key insert (contract B.2.4).
 */
function ja_v3_idempotency_is_replay(PDO $pdo, string $table, string $key, string $fingerprint, mixed &$body): bool
{
    $body = null;
    try {
        $row = ja_v3_idempotency_lookup($pdo, $table, $key);
    } catch (Throwable) {
        return false;
    }
    if ($row === null || !hash_equals($row['fingerprint'], $fingerprint)) {
        return false;
    }
    if ($row['response_body'] === null || $row['response_body'] === '') {
        return false;
    }
    $decoded = json_decode($row['response_body'], true);
    if (!is_array($decoded)) {
        return false;
    }
    $body = $decoded;
    return true;
}

/**
 * Resolves a keyed request from the stored row after its insert failed:
 * same fingerprint with a body is a replay, a different fingerprint a
 * mismatch, a body-less row a request still running. No row (or an
 * unreadable table) means the insert failed for another reason, and the
 * original error is answered.
 */
function ja_v3_idempotency_conflict(PDO $pdo, string $table, string $key, string $fingerprint, Throwable $failure): JaV3Problem
{
    try {
        $row = ja_v3_idempotency_lookup($pdo, $table, $key);
    } catch (Throwable) {
        $row = null;
    }
    if ($row !== null) {
        if (!hash_equals($row['fingerprint'], $fingerprint)) {
            return new JaV3Problem('Idempotency mismatch', 409, 'idempotency_mismatch', 'Idempotency-Key was already used for a different request');
        }
        // Same fingerprint but no body yet: that request is still running.
        return new JaV3Problem('Idempotency in progress', 409, 'idempotency_in_progress', 'another request with this Idempotency-Key is still running');
    }
    return new JaV3Problem('Server error', 500, 'server_error', 'database error: ' . $failure->getMessage());
}

/**
 * Runs one keyed single write in a transaction with its key row (contract
 * B.2.4): insert the key, run the write, store the success body, commit.
 * Any failure rolls back, so a failed request leaves no key behind. A
 * failed key insert rolls back and is resolved by lookup — never by
 * driver-specific duplicate-key codes alone.
 *
 * @param callable(): array $run the write, returning its success body
 * @return array{0: int, 1: array, 2?: string, 3?: array<string, string>}
 */
function ja_v3_idempotent_execute(PDO $pdo, string $table, string $key, string $fingerprint, callable $run): array
{
    $inTransaction = false;
    try {
        try {
            $pdo->beginTransaction();
            $inTransaction = true;
        } catch (PDOException $e) {
            throw new JaV3Problem('Server error', 500, 'server_error', 'database error: ' . $e->getMessage());
        }
        try {
            ja_v3_idempotency_insert($pdo, $table, $key, $fingerprint);
        } catch (Throwable $insertFailure) {
            ja_v3_idempotency_rollback($pdo);
            $inTransaction = false;
            if (ja_v3_idempotency_is_replay($pdo, $table, $key, $fingerprint, $replayBody)) {
                return [200, $replayBody, 'application/json; charset=utf-8', ['Idempotency-Replayed' => 'true']];
            }
            throw ja_v3_idempotency_conflict($pdo, $table, $key, $fingerprint, $insertFailure);
        }
        $body = $run();
        ja_v3_idempotency_store($pdo, $table, $key, $body);
        try {
            $pdo->commit();
            $inTransaction = false;
        } catch (PDOException $e) {
            throw new JaV3Problem('Server error', 500, 'server_error', 'database error: ' . $e->getMessage());
        }
        return [200, $body];
    } catch (Throwable $e) {
        if ($inTransaction) {
            ja_v3_idempotency_rollback($pdo);
        }
        if ($e instanceof JaV3Problem) {
            throw $e;
        }
        throw new JaV3Problem('Server error', 500, 'server_error', get_class($e) . ': ' . $e->getMessage());
    }
}

/**
 * The step index of a `{ "$insertId": k }` parameter value, or null when the
 * object is not exactly that shape (the one object a batch step parameter may
 * carry; contract B.2.3).
 */
function ja_v3_insert_ref_index(array $value): ?int
{
    if (count($value) !== 1 || !array_key_exists('$insertId', $value)) {
        return null;
    }
    $k = $value['$insertId'];
    return is_int($k) && $k >= 0 ? $k : null;
}

/**
 * params is a URL-encoded JSON object (GET) or a JSON object (write body).
 * Absent means an empty object; anything else than an object is refused.
 */
function ja_v3_parse_params(mixed $raw): array
{
    if ($raw === null || $raw === '') {
        return [];
    }
    if (is_string($raw)) {
        $raw = json_decode($raw, true);
        if (!is_array($raw)) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'params is not valid JSON');
        }
    }
    if (!is_array($raw) || (array_is_list($raw) && $raw !== [])) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'params must be a JSON object');
    }
    return $raw;
}

/**
 * filter is a URL-encoded JSON array of {column, op, value} objects.
 */
function ja_v3_parse_filters(mixed $raw): array
{
    if ($raw === null || $raw === '') {
        return [];
    }
    if (is_string($raw)) {
        $raw = json_decode($raw, true);
    }
    if (!is_array($raw) || !array_is_list($raw)) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'filter must be a JSON array');
    }
    return $raw;
}

/**
 * Validates params against the query's declared names and returns the
 * expanded SQL plus the named bindings. Client parameters come from the
 * request; server parameters come only from the auth hook's supplied values.
 * A client-sent server parameter name is refused with 400; a declared server
 * parameter the hook did not supply (or supplied as a non-scalar) is refused
 * with 403 and the query never runs. Missing and unknown client names are
 * refused.
 *
 * A parameter declared in `array_params` must arrive as a JSON array of
 * scalars; every `:name` occurrence in the SQL expands into one uniquely
 * named bound placeholder per element (never concatenated), so the same name
 * used twice works. The element bound is the existing
 * `filters.max_in_values` (default 100). A scalar client parameter refuses an
 * array value, as before.
 *
 * @param array<string, mixed> $serverParams hook-supplied server values
 * @return array{0: string, 1: array<string, scalar|null>}
 */
function ja_v3_bind_params(array $config, array $queryDef, array $params, array $serverParams = []): array
{
    $declared = ja_v3_declared_params($queryDef);
    $serverDeclared = ja_v3_declared_server_params($queryDef);
    $arrayDeclared = ja_v3_declared_array_params($queryDef);

    foreach ($serverDeclared as $parameter) {
        if (in_array($parameter, $declared, true)) {
            throw new JaV3Problem('Server error', 500, 'server_error', "server parameter $parameter is also declared as a client parameter");
        }
    }
    foreach ($arrayDeclared as $parameter) {
        if (!in_array($parameter, $declared, true) || in_array($parameter, $serverDeclared, true)) {
            throw new JaV3Problem('Server error', 500, 'server_error', "array parameter $parameter is not a declared client parameter");
        }
    }

    // The declaration and the SQL must agree; a mismatch is a config error.
    // ja_v3_sql_placeholders ignores :: casts, like the PostgreSQL PDO driver.
    $placeholders = ja_v3_sql_placeholders((string) $queryDef['sql']);
    foreach ($placeholders as $placeholder) {
        if (!in_array($placeholder, $declared, true) && !in_array($placeholder, $serverDeclared, true)) {
            throw new JaV3Problem('Server error', 500, 'server_error', "placeholder :$placeholder is not declared");
        }
    }
    foreach (array_merge($declared, $serverDeclared) as $parameter) {
        if (!in_array($parameter, $placeholders, true)) {
            throw new JaV3Problem('Server error', 500, 'server_error', "declared parameter $parameter is not in the sql");
        }
    }

    $maxInValues = max(1, (int) ($config['filters']['max_in_values'] ?? 100));
    $bindings = [];
    $arrayValues = [];
    foreach ($declared as $parameter) {
        if (!array_key_exists($parameter, $params)) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', "missing declared parameter: $parameter");
        }
        $value = $params[$parameter];
        if (in_array($parameter, $arrayDeclared, true)) {
            if (!is_array($value) || !array_is_list($value)) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', "parameter $parameter must be an array");
            }
            if ($value === [] || count($value) > $maxInValues) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', "parameter $parameter must hold 1 to $maxInValues values");
            }
            $elements = [];
            foreach ($value as $item) {
                $elements[] = ja_v3_scalar($item, "parameter $parameter element");
            }
            $arrayValues[$parameter] = $elements;
            continue;
        }
        $bindings[$parameter] = ja_v3_scalar($value, "parameter $parameter");
    }

    foreach ($params as $key => $value) {
        if (in_array($key, $serverDeclared, true)) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', "server-supplied parameter must not be sent: $key");
        }
        if (!in_array($key, $declared, true)) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', "unknown parameter: $key");
        }
    }

    foreach ($serverDeclared as $parameter) {
        if (!array_key_exists($parameter, $serverParams)) {
            throw new JaV3Problem('Forbidden', 403, 'forbidden', "missing server parameter: $parameter");
        }
        $value = $serverParams[$parameter];
        if (!is_scalar($value) && $value !== null) {
            throw new JaV3Problem('Forbidden', 403, 'forbidden', "server parameter $parameter must be a scalar");
        }
        $bindings[$parameter] = $value;
    }

    // Expand each array placeholder occurrence into one unique named
    // placeholder per element. Generated names cannot collide with declared
    // names because PDO refuses repeated named placeholders in a statement,
    // and ja_f/ja_limit/ja_offset are reserved by construction here.
    $occurrence = 0;
    $expanded = preg_replace_callback(
        '/(?<!:):([A-Za-z_][A-Za-z0-9_]*)/',
        static function (array $match) use ($arrayValues, &$bindings, &$occurrence): string {
            $name = $match[1];
            if (!isset($arrayValues[$name])) {
                return $match[0];
            }
            $occurrence++;
            $generated = [];
            foreach ($arrayValues[$name] as $position => $element) {
                $key = "ja_a{$occurrence}_{$position}";
                $bindings[$key] = $element;
                $generated[] = ':' . $key;
            }
            return implode(', ', $generated);
        },
        (string) $queryDef['sql'],
    );

    return [$expanded ?? (string) $queryDef['sql'], $bindings];
}

function ja_v3_scalar(mixed $value, string $what): mixed
{
    if (is_scalar($value) || $value === null) {
        return $value;
    }
    throw new JaV3Problem('Bad request', 400, 'bad_request', $what . ' must be a scalar');
}

/**
 * Validates the filters against the query's allowlist and canonical
 * operators, and fills the `{filters}` marker with the WHERE conditions.
 * Without the marker any filter is refused.
 *
 * @return array{0: string, 1: array<string, mixed>}
 */
function ja_v3_build_filters(array $config, array $queryDef, string $sql, array $filters): array
{
    $allowed = is_array($queryDef['filters'] ?? null) ? $queryDef['filters'] : [];
    $markerCount = substr_count($sql, '{filters}');
    if ($markerCount > 1) {
        throw new JaV3Problem('Server error', 500, 'server_error', 'query has more than one {filters} marker');
    }
    if ($filters !== [] && $markerCount === 0) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'query does not accept filters');
    }

    $parts = [];
    $bindings = [];
    $index = 0;
    foreach ($filters as $filter) {
        if (!is_array($filter) || array_is_list($filter)) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'filter entry is not an object');
        }
        $column = $filter['column'] ?? null;
        $op = $filter['op'] ?? null;
        if (!is_string($column) || !is_string($op)) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'filter column or op missing');
        }
        if (preg_match(JA_V3_COLUMN_PATTERN, $column) !== 1) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', "filter column $column is not a valid identifier");
        }
        if (!in_array($column, $allowed, true)) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', "filter column $column is not allowed");
        }
        $operator = JA_V3_OPERATORS[$op] ?? null;
        if ($operator === null) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', "filter op $op is not allowed");
        }

        $value = $filter['value'] ?? null;
        $prefix = 'ja_f' . $index;
        $index++;
        if ($operator === 'BETWEEN') {
            if (!is_array($value) || !array_is_list($value) || count($value) !== 2) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', 'between needs exactly 2 values');
            }
            $bindings[$prefix . 'a'] = ja_v3_scalar($value[0], 'between value');
            $bindings[$prefix . 'b'] = ja_v3_scalar($value[1], 'between value');
            $parts[] = "$column BETWEEN :{$prefix}a AND :{$prefix}b";
            continue;
        }
        if ($operator === 'IN' || $operator === 'NOT IN') {
            if (!is_array($value) || !array_is_list($value) || count($value) < 1) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', "$op needs a non-empty array");
            }
            // The same bound the array parameters use (contract B.4/B.5):
            // filters.max_in_values, default 100.
            $maxInValues = max(1, (int) ($config['filters']['max_in_values'] ?? 100));
            if (count($value) > $maxInValues) {
                throw new JaV3Problem('Bad request', 400, 'bad_request', "$op allows at most $maxInValues values");
            }
            $placeholders = [];
            foreach ($value as $position => $item) {
                $key = $prefix . '_' . $position;
                $bindings[$key] = ja_v3_scalar($item, "$op value");
                $placeholders[] = ':' . $key;
            }
            $parts[] = $column . ' ' . $operator . ' (' . implode(', ', $placeholders) . ')';
            continue;
        }
        $bindings[$prefix] = ja_v3_scalar($value, 'filter value');
        $parts[] = "$column $operator :$prefix";
    }

    $fragment = $parts === [] ? '1 = 1' : implode(' AND ', $parts);
    return [str_replace('{filters}', $fragment, $sql), $bindings];
}

/**
 * Strict paging (B.6): paging happens only when page is present. page and
 * size must be integers; page < 1, non-integer page/size and size < 1 are
 * refused; size above the maximum is clamped; a missing size uses the
 * default. The optional total field is "true" (the default) or "false"
 * (case-insensitive); any other value is refused, and without page it is
 * ignored exactly as size is. Returns null when page is absent,
 * array{0: int, 1: int, 2: bool} otherwise.
 */
function ja_v3_paging(array $config, array $query): ?array
{
    if (!array_key_exists('page', $query)) {
        return null;
    }
    $paging = is_array($config['paging'] ?? null) ? $config['paging'] : [];
    $defaultSize = max(1, (int) ($paging['default_size'] ?? 20));
    $maxSize = max(1, (int) ($paging['max_size'] ?? 100));

    $page = ja_v3_integer($query['page'], 'page');
    if ($page < 1) {
        throw new JaV3Problem('Bad request', 400, 'bad_request', 'page must be at least 1');
    }
    $page = min($page, JA_MAX_PAGE);
    $size = $defaultSize;
    if (array_key_exists('size', $query)) {
        $size = ja_v3_integer($query['size'], 'size');
        if ($size < 1) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'size must be at least 1');
        }
    }
    // total: "true" (default) or "false", case-insensitive; anything else is
    // refused. Without page this function never runs, so total is ignored
    // exactly as size is on an unpaged read.
    $wantTotal = true;
    if (array_key_exists('total', $query)) {
        $totalValue = $query['total'];
        if (!is_string($totalValue) && !is_int($totalValue) && !is_bool($totalValue)) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'total must be true or false');
        }
        $totalText = strtolower(trim((string) $totalValue));
        if ($totalText === 'true') {
            $wantTotal = true;
        } elseif ($totalText === 'false') {
            $wantTotal = false;
        } else {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'total must be true or false');
        }
    }
    return [$page, min($size, $maxSize), $wantTotal];
}

function ja_v3_integer(mixed $value, string $what): int
{
    if (is_int($value)) {
        return $value;
    }
    if (is_string($value) && preg_match('/^-?\d+$/', $value) === 1) {
        return (int) $value;
    }
    throw new JaV3Problem('Bad request', 400, 'bad_request', "$what must be an integer");
}

/**
 * The keyset columns a query declares, validated the way the configuration
 * check (check_v3.php) validates them: an ordered list of 1 to 3 entries,
 * each a {column, order} pair with an identifier-pattern column, no column
 * repeated and order asc|desc. A broken declaration on a keyset read is a
 * configuration error (500) — the check reports it earlier; this is the
 * request path's own refusal so SQL is never built from a bad column.
 *
 * @return list<array{column: string, order: string}>
 */
function ja_v3_keyset_columns(array $queryDef): array
{
    $declared = $queryDef['keyset'] ?? null;
    if (!is_array($declared) || !array_is_list($declared) || count($declared) < 1 || count($declared) > 3) {
        throw new JaV3Problem('Server error', 500, 'server_error', 'keyset must declare 1 to 3 columns');
    }
    $columns = [];
    $seen = [];
    foreach ($declared as $entry) {
        if (!is_array($entry) || array_is_list($entry)) {
            throw new JaV3Problem('Server error', 500, 'server_error', 'keyset entry must be an object');
        }
        $column = $entry['column'] ?? null;
        $order = $entry['order'] ?? null;
        if (!is_string($column) || preg_match(JA_V3_COLUMN_PATTERN, $column) !== 1) {
            throw new JaV3Problem('Server error', 500, 'server_error', 'keyset column is not a valid identifier');
        }
        if (isset($seen[$column])) {
            throw new JaV3Problem('Server error', 500, 'server_error', "keyset column $column is repeated");
        }
        $seen[$column] = true;
        if ($order !== 'asc' && $order !== 'desc') {
            throw new JaV3Problem('Server error', 500, 'server_error', 'keyset order must be asc or desc');
        }
        $columns[] = ['column' => $column, 'order' => $order];
    }
    return $columns;
}

/**
 * Decodes and validates a received keyset cursor: base64url of the small JSON
 * object `{ "v": 1, "values": [...] }` — the exact shape the adapter itself
 * mints. Anything else (not base64url, another version or shape, the wrong
 * number of values, a null or non-scalar value) is 400 bad_request. The
 * cursor carries no secret and needs no signature (contract B.6).
 *
 * @param list<array{column: string, order: string}> $columns
 * @return list<scalar>
 */
function ja_v3_cursor_values(string $cursor, array $columns): array
{
    $bad = static fn (): JaV3Problem => new JaV3Problem('Bad request', 400, 'bad_request', 'after is not a valid cursor');
    if (preg_match('/^[A-Za-z0-9_-]+$/', $cursor) !== 1 || strlen($cursor) % 4 === 1) {
        throw $bad();
    }
    $standard = strtr($cursor, '-_', '+/');
    $standard .= str_repeat('=', (4 - strlen($standard) % 4) % 4);
    $json = base64_decode($standard, true);
    if ($json === false) {
        throw $bad();
    }
    $decoded = json_decode($json, true);
    if (!is_array($decoded) || array_is_list($decoded) || count($decoded) !== 2
        || ($decoded['v'] ?? null) !== 1
        || !is_array($decoded['values'] ?? null) || !array_is_list($decoded['values'])) {
        throw $bad();
    }
    $values = $decoded['values'];
    if (count($values) !== count($columns)) {
        throw $bad();
    }
    foreach ($values as $value) {
        if (!is_scalar($value)) {
            throw $bad();
        }
    }
    return $values;
}

/**
 * Mints the opaque cursor of one row: base64url of `{ "v": 1, "values": [...] }`
 * with the row's keyset values. The row MUST carry every keyset column with a
 * non-NULL scalar — anything else is a configuration error (500), never a
 * guessed page position (contract B.6).
 *
 * @param list<array{column: string, order: string}> $columns
 * @param array<string, mixed> $row
 */
function ja_v3_mint_cursor(array $columns, array $row): string
{
    $values = [];
    foreach ($columns as $entry) {
        if (!array_key_exists($entry['column'], $row)) {
            throw new JaV3Problem('Server error', 500, 'server_error', "keyset column {$entry['column']} is missing from the result row");
        }
        $value = $row[$entry['column']];
        if ($value === null || !is_scalar($value)) {
            throw new JaV3Problem('Server error', 500, 'server_error', "keyset column {$entry['column']} is NULL in a result row");
        }
        $values[] = $value;
    }
    $json = json_encode(['v' => 1, 'values' => $values], JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
    return rtrim(strtr(base64_encode($json === false ? '' : $json), '+/', '-_'), '=');
}

/**
 * Runs one keyset page (contract B.6): the filtered SQL wrapped exactly as
 * page paging wraps it, plus the portable row-value condition
 * `(c1 > ?) OR (c1 = ? AND c2 > ?)` (with `<` for desc columns), the keyset
 * ORDER BY, and a `size + 1` LIMIT. All cursor values are bound. No COUNT
 * ever runs and no OFFSET grows with depth.
 */
function ja_v3_run_keyset(array $config, PDO $pdo, string $sql, array $bindings, array $queryDef, ?string $after, ?int $sizeValue, ?int $timeout = null): array
{
    $columns = ja_v3_keyset_columns($queryDef);
    $cursorValues = $after === null ? null : ja_v3_cursor_values($after, $columns);

    $paging = is_array($config['paging'] ?? null) ? $config['paging'] : [];
    $size = $sizeValue ?? max(1, (int) ($paging['default_size'] ?? 20));
    $size = min($size, max(1, (int) ($paging['max_size'] ?? 100)));

    $condition = '';
    $keysetBindings = [];
    if ($cursorValues !== null) {
        $terms = [];
        foreach ($columns as $i => $entry) {
            $equals = [];
            for ($j = 0; $j < $i; $j++) {
                $equals[] = $columns[$j]['column'] . ' = :ja_k' . $j . '_' . $i;
                $keysetBindings['ja_k' . $j . '_' . $i] = $cursorValues[$j];
            }
            $operator = $entry['order'] === 'desc' ? '<' : '>';
            $equals[] = $entry['column'] . ' ' . $operator . ' :ja_k' . $i . '_' . $i;
            $keysetBindings['ja_k' . $i . '_' . $i] = $cursorValues[$i];
            $terms[] = '(' . implode(' AND ', $equals) . ')';
        }
        $condition = ' WHERE ' . implode(' OR ', $terms);
    }
    $orderBy = implode(', ', array_map(
        static fn (array $entry): string => $entry['column'] . ' ' . strtoupper($entry['order']),
        $columns,
    ));
    $allBindings = $bindings + $keysetBindings + ['ja_limit' => $size + 1];
    $statement = ja_v3_prepare($pdo,
        'SELECT * FROM (' . $sql . ') AS ja_page' . $condition . ' ORDER BY ' . $orderBy . ' LIMIT :ja_limit', $timeout);
    ja_v3_execute($statement, $allBindings, $timeout);
    $rows = $statement->fetchAll(PDO::FETCH_ASSOC);
    if ($pdo->inTransaction()) {
        $pdo->commit();
    }
    $hasMore = count($rows) > $size;
    if ($hasMore) {
        $rows = array_slice($rows, 0, $size);
    }
    $next = null;
    if ($hasMore) {
        $next = ja_v3_mint_cursor($columns, $rows[count($rows) - 1]);
    }
    return [200, [
        'data' => $rows,
        'page' => ['size' => $size, 'hasMore' => $hasMore, 'next' => $next],
    ]];
}

/**
 * Runs the filtered query for one page and counts the total over the same
 * filtered query. LIMIT/OFFSET are bound as named parameters too.
 *
 * When a total is requested (the default), the COUNT and the page query run
 * on this one connection inside one transaction, ended on every path
 * (commit or roll back, including errors), so a concurrent write between
 * them cannot make total disagree with the rows — on the databases that
 * give a consistent snapshot without read locks (MySQL/MariaDB
 * REPEATABLE READ, already its default; PostgreSQL REPEATABLE READ; SQLite,
 * where a transaction is already a snapshot). On every other driver the
 * default isolation level is kept: REPEATABLE READ elsewhere (SQL Server)
 * takes shared locks on everything the COUNT reads and would block writers.
 * With total=false no COUNT runs at all: size + 1 rows are fetched, at most
 * size returned, and the envelope carries hasMore instead of total.
 */
function ja_v3_run_paged(PDO $pdo, string $sql, array $bindings, int $page, int $size, bool $wantTotal = true, ?int $timeout = null): array
{
    $offset = ($page - 1) * $size;
    if (!$wantTotal) {
        $pageBindings = $bindings + ['ja_limit' => $size + 1, 'ja_offset' => $offset];
        $statement = ja_v3_prepare($pdo, 'SELECT * FROM (' . $sql . ') AS ja_page LIMIT :ja_limit OFFSET :ja_offset', $timeout);
        ja_v3_execute($statement, $pageBindings, $timeout);
        $rows = $statement->fetchAll(PDO::FETCH_ASSOC);
        if ($pdo->inTransaction()) {
            $pdo->commit();
        }
        $hasMore = count($rows) > $size;
        if ($hasMore) {
            $rows = array_slice($rows, 0, $size);
        }
        return [200, [
            'data' => $rows,
            'page' => ['page' => $page, 'size' => $size, 'hasMore' => $hasMore],
        ]];
    }

    $driver = '';
    try {
        $driver = strtolower((string) $pdo->getAttribute(PDO::ATTR_DRIVER_NAME));
    } catch (Throwable) {
        $driver = '';
    }
    $inTransaction = false;
    try {
        // PDO::beginTransaction() takes no argument; the isolation level is
        // set with a statement as the transaction's first statement where
        // the driver needs one (see ja_v3_paging_isolation_statement).
        $pdo->beginTransaction();
        $inTransaction = true;
        $isolationStatement = ja_v3_paging_isolation_statement($driver);
        if ($isolationStatement !== null) {
            $pdo->exec($isolationStatement);
        }

        $count = ja_v3_prepare($pdo, 'SELECT COUNT(*) FROM (' . $sql . ') AS ja_count', $timeout);
        ja_v3_execute($count, $bindings, $timeout);
        $total = (int) $count->fetchColumn();

        $pageBindings = $bindings + ['ja_limit' => $size, 'ja_offset' => $offset];
        $statement = ja_v3_prepare($pdo, 'SELECT * FROM (' . $sql . ') AS ja_page LIMIT :ja_limit OFFSET :ja_offset', $timeout);
        ja_v3_execute($statement, $pageBindings, $timeout);
        $rows = $statement->fetchAll(PDO::FETCH_ASSOC);

        $pdo->commit();
        $inTransaction = false;
    } catch (Throwable $e) {
        if ($inTransaction) {
            try {
                if ($pdo->inTransaction()) {
                    $pdo->rollBack();
                }
            } catch (Throwable) {
                // The original failure is the one to report.
            }
            $inTransaction = false;
        }
        if ($e instanceof JaV3Problem) {
            throw $e;
        }
        throw new JaV3Problem('Server error', 500, 'server_error', 'database error: ' . $e->getMessage());
    }

    return [200, [
        'data' => $rows,
        'page' => ['page' => $page, 'size' => $size, 'total' => $total],
    ]];
}

/**
 * The isolation statement a paged read runs as its transaction's first
 * statement (contract B.6), or null when the driver needs none. Pure: the
 * PDO driver name in, the statement (or null) out — so every branch is
 * unit-testable without a live database, PostgreSQL included.
 *
 * Only PostgreSQL needs one: its default READ COMMITTED does not snapshot
 * the COUNT and the page together, so the read asks for REPEATABLE READ.
 * MySQL/MariaDB already defaults to REPEATABLE READ and a SQLite
 * transaction is already a snapshot, so they begin plainly. Every other
 * driver (SQL Server included) keeps its default level: REPEATABLE READ
 * there takes shared locks on everything the COUNT reads and would block
 * writers, so it is never raised.
 */
function ja_v3_paging_isolation_statement(string $driver): ?string
{
    return match (strtolower(trim($driver))) {
        'pgsql' => 'SET TRANSACTION ISOLATION LEVEL REPEATABLE READ',
        default => null,
    };
}

/**
 * Binds every value by name with its PDO type and executes. Named binding
 * keeps driver quirks (LIMIT placeholders, repeated names) out of the
 * callers.
 *
 * @param array<string, scalar|null> $bindings
 */
function ja_v3_execute(PDOStatement $statement, array $bindings, ?int $timeout = null): void
{
    foreach ($bindings as $name => $value) {
        $type = match (true) {
            is_int($value) => PDO::PARAM_INT,
            is_bool($value) => PDO::PARAM_BOOL,
            $value === null => PDO::PARAM_NULL,
            default => PDO::PARAM_STR,
        };
        $statement->bindValue(':' . $name, $value, $type);
    }
    try {
        $statement->execute();
    } catch (PDOException $e) {
        if ($timeout !== null && $timeout > 0 && ja_v3_is_timeout_error($e)) {
            throw ja_v3_timeout_problem($e, $timeout);
        }
        throw new JaV3Problem('Server error', 500, 'server_error', 'database error: ' . $e->getMessage());
    }
}

/**
 * The effective time limit in whole seconds for one query (contract
 * B.3.1): the query's own `timeout` when it is a positive integer, else the
 * adapter-wide `v3.query_timeout` default under the same rule, else null
 * (no limit, exactly as before). An invalid configured value is treated as
 * unset at request time; the configuration check reports it.
 */
function ja_v3_query_timeout(array $config, array $queryDef): ?int
{
    $own = ja_v3_timeout_value($queryDef['timeout'] ?? null);
    if ($own !== null) {
        return $own;
    }
    $v3 = is_array($config['v3'] ?? null) ? $config['v3'] : [];
    return ja_v3_timeout_value($v3['query_timeout'] ?? null);
}

/** A configured timeout as a positive whole-second integer, or null when unset/invalid. */
function ja_v3_timeout_value(mixed $value): ?int
{
    if (is_int($value)) {
        return $value > 0 ? $value : null;
    }
    if (is_string($value) && preg_match('/^\d+$/', $value) === 1) {
        $seconds = (int) $value;
        return $seconds > 0 ? $seconds : null;
    }
    return null;
}

/**
 * The PDO driver name of a connection, lowercased, or '' when unreadable.
 */
function ja_v3_pdo_driver(PDO $pdo): string
{
    try {
        return strtolower(trim((string) $pdo->getAttribute(PDO::ATTR_DRIVER_NAME)));
    } catch (Throwable) {
        return '';
    }
}

/**
 * True when this driver has a mechanism the adapter can bound a statement
 * with (contract B.3.1): pgsql (`statement_timeout`), mysql
 * (`MAX_EXECUTION_TIME`, SELECTs only) and sqlsrv (the query-timeout
 * attribute). sqlite and every other driver enforce nothing.
 */
function ja_v3_timeout_supported_driver(string $driver): bool
{
    return in_array(strtolower(trim($driver)), ['pgsql', 'mysql', 'sqlsrv'], true);
}

/**
 * Prepares a query statement, applying its time limit first where the
 * driver offers a mechanism (contract B.3.1). PDO has no portable timeout,
 * so per driver: sqlsrv gets its query-timeout connection attribute;
 * pgsql gets SET LOCAL statement_timeout (beginning a transaction when the
 * caller has none — the caller ends it); mysql gets SET SESSION
 * MAX_EXECUTION_TIME before a SELECT. Bookkeeping statements never come
 * through here, so they never carry a limit.
 */
function ja_v3_prepare(PDO $pdo, string $sql, ?int $timeout): PDOStatement
{
    if ($timeout !== null && $timeout > 0) {
        $driver = ja_v3_pdo_driver($pdo);
        if ($driver === 'sqlsrv') {
            try {
                $pdo->setAttribute(PDO::SQLSRV_ATTR_QUERY_TIMEOUT, $timeout);
            } catch (Throwable) {
                // An unsupported attribute must not fail the query; the
                // limit simply is not enforced on this build.
            }
        } else {
            $statement = ja_v3_timeout_statement($driver, $timeout, ja_v3_sql_first_keyword($sql));
            if ($statement !== null) {
                if ($driver === 'pgsql' && !$pdo->inTransaction()) {
                    $pdo->beginTransaction();
                }
                $pdo->exec($statement);
            }
        }
    }
    return $pdo->prepare($sql);
}

/**
 * The exact per-driver statement that applies a time limit (contract
 * B.3.1), or null when the driver has no SQL-level mechanism. Pure: the
 * PDO driver name, the whole-second limit and the statement's first SQL
 * keyword in, the statement out — so every branch is unit-testable
 * without a live database, exactly like the paging isolation statement.
 *
 * - pgsql: `SET LOCAL statement_timeout = <milliseconds>` — a bare
 *   integer in milliseconds, which PostgreSQL reads as milliseconds with
 *   no quoting (an unquoted unit suffix such as `30s` is a syntax error;
 *   only a quoted string may carry one). SET LOCAL needs a transaction:
 *   ja_v3_prepare begins one when the caller has none.
 * - mysql: `SET SESSION MAX_EXECUTION_TIME = <milliseconds>` — MySQL
 *   bounds SELECT statements only, so a non-SELECT gets no statement.
 * - sqlsrv: no SQL statement — the limit rides the PDO query-timeout
 *   connection attribute in ja_v3_prepare, so this returns null.
 * - sqlite and every other driver: null (nothing is enforced).
 */
function ja_v3_timeout_statement(string $driver, int $timeoutSeconds, string $firstKeyword): ?string
{
    $milliseconds = $timeoutSeconds * 1000;
    return match (strtolower(trim($driver))) {
        'pgsql' => 'SET LOCAL statement_timeout = ' . $milliseconds,
        'mysql' => strtolower(trim($firstKeyword)) === 'select'
            ? 'SET SESSION MAX_EXECUTION_TIME = ' . $milliseconds
            : null,
        default => null,
    };
}

/**
 * True when a PDO failure reports a statement stopped by a time limit
 * (contract B.3.1) — exactly three signals, nothing more:
 * - pgsql `statement_timeout`: SQLSTATE `57014`;
 * - mysql `MAX_EXECUTION_TIME` expiry: driver error code `3024`;
 * - sqlsrv "Query timeout expired": SQLSTATE `HYT00`.
 * SQL Server error 105 is deliberately NOT one ("Unclosed quotation mark
 * after the character string" — a syntax error). Anything else keeps the
 * generic 500.
 */
function ja_v3_is_timeout_error(PDOException $e): bool
{
    $info = $e->errorInfo;
    $sqlState = is_array($info) && isset($info[0]) ? (string) $info[0] : (string) $e->getCode();
    $driverCode = is_array($info) && isset($info[1]) ? (int) $info[1] : 0;
    if ($sqlState === '57014' || $sqlState === 'HYT00') {
        return true;
    }
    return $driverCode === 3024;
}

/** The 504 timeout problem for a statement stopped by its limit (contract B.3.1/B.7). */
function ja_v3_timeout_problem(PDOException $e, ?int $timeout): JaV3Problem
{
    $seconds = $timeout !== null && $timeout > 0 ? $timeout : 0;
    return new JaV3Problem(
        'Query timeout',
        504,
        'timeout',
        'database error: ' . $e->getMessage() . " (query timeout after {$seconds}s)",
    );
}

function ja_v3_is_json_content_type(?string $contentType): bool
{
    if ($contentType === null) {
        return false;
    }
    $base = strtolower(trim(explode(';', $contentType)[0]));
    return $base === 'application/json';
}
