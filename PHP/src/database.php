<?php

declare(strict_types=1);

require_once __DIR__ . '/http.php';

/**
 * The query engine: allowlisted queries per host, bound parameters,
 * validated filters and bounded paging. The contract is specified in
 * docs/backend-contract.md (repository root).
 */

/**
 * The only signs an adapter accepts, mapped to fixed SQL operators.
 * The client already sends value arrays for in/i, notin/ni and btw/between;
 * the adapter re-validates everything regardless.
 */
const JA_SIGN_OPERATORS = [
    'eq' => '=',
    'ne' => '<>',
    'lt' => '<',
    'le' => '<=',
    'gt' => '>',
    'ge' => '>=',
    'like' => 'LIKE',
    'in' => 'IN',
    'i' => 'IN',
    'notin' => 'NOT IN',
    'ni' => 'NOT IN',
    'btw' => 'BETWEEN',
    'between' => 'BETWEEN',
];

const JA_MAX_PAGE = 10000;

/**
 * Entry point for json_adapter.php and the tests: returns
 * array{0: int, 1: array} — an HTTP status and a response body. Expected
 * refusals are HTTP 200 with code 0 so the client's success handler can read
 * the message; only unhandled failures answer 5xx.
 */
function ja_handle_query(array $config, string $method, array $payload): array
{
    try {
        return ja_run_query_request($config, strtoupper($method), $payload);
    } catch (JaError $e) {
        ja_log($config, 'query refused: ' . $e->clientMessage, $e->logDetail);
        return [$e->status, ja_error_response($config, $e->clientMessage, $e->logDetail)];
    } catch (Throwable $e) {
        $detail = get_class($e) . ': ' . $e->getMessage();
        ja_log($config, 'query failed', $detail);
        return [500, ja_error_response($config, 'server error', $detail)];
    }
}

function ja_run_query_request(array $config, string $method, array $payload): array
{
    if (!in_array($method, ['GET', 'POST', 'PUT', 'DELETE'], true)) {
        throw new JaError('method not allowed', "method $method", 405);
    }

    $type = $payload['ja_type'] ?? null;
    if (!is_string($type) || !in_array($type, ['getDBFunc', 'getDBCust', 'setDBFunc'], true)) {
        throw new JaError('bad request', 'ja_type ' . var_export($type, true));
    }

    // Auth runs before host and name lookups so refusals leak nothing.
    $isWrite = $type === 'setDBFunc' && $method !== 'GET';
    if (ja_auth_configured($config)) {
        if (!ja_call_auth_hook($config, $method, $isWrite)) {
            throw new JaError('unauthorized', "auth hook denied $method $type");
        }
    } elseif ($isWrite) {
        throw new JaError('unauthorized', 'auth hook is not configured; writes are refused');
    }

    $hostName = $payload['ja_host'] ?? null;
    $hostKey = is_string($hostName) ? $hostName : '';
    if ($hostKey === '') {
        $hostKey = is_string($config['default_host'] ?? null) ? $config['default_host'] : '';
    }
    $host = $config['hosts'][$hostKey] ?? null;
    if ($hostKey === '' || !is_array($host)) {
        throw new JaError('unknown host', 'ja_host ' . var_export($hostName, true));
    }

    $name = $payload['ja_name'] ?? null;
    if (!is_string($name) || $name === '') {
        throw new JaError('unknown query', 'ja_name missing');
    }
    $queryDef = $host['queries'][$name] ?? null;
    if (!is_array($queryDef) || !is_string($queryDef['sql'] ?? null)) {
        throw new JaError('unknown query', "ja_name $name on host $hostKey");
    }

    ja_check_method_type($method, $type, $queryDef, $name);

    $sql = rtrim($queryDef['sql'], " \t\r\n;");
    $filters = ja_normalize_filters($payload['ja_filter'] ?? null);
    $markerCount = substr_count($sql, '{filters}');
    if ($markerCount > 1) {
        throw new JaError('server error', "query $name has more than one {filters} marker", 500);
    }
    if ($filters !== [] && $markerCount === 0) {
        // Refusing beats dropping a condition: without its WHERE a targeted
        // update or delete becomes a full-table write.
        throw new JaError('invalid filter', "query $name does not accept filters");
    }

    [$fragment, $filterValues] = ja_build_filters($queryDef, $filters, $config);
    $bindings = ja_merge_bindings($queryDef['sql'], $params = ja_normalize_params($payload['ja_param'] ?? []), $filterValues);

    $pdo = ja_open_database($host);

    if ($isWrite) {
        $statement = ja_prepare($pdo, str_replace('{filters}', $fragment, $sql), $bindings);
        $statement->execute($bindings);
        $data = ['affected' => $statement->rowCount()];
        $insertId = $pdo->lastInsertId();
        if ($insertId !== '' && $insertId !== '0') {
            $data['insert_id'] = $insertId;
        }
        return [200, ['code' => 1, 'data' => $data]];
    }

    if ($method !== 'GET' || !ja_paging_requested($payload['ja_paging'] ?? null)) {
        $statement = ja_prepare($pdo, str_replace('{filters}', $fragment, $sql), $bindings);
        $statement->execute($bindings);
        return [200, ['code' => 1, 'data' => $statement->fetchAll(PDO::FETCH_ASSOC)]];
    }

    return ja_run_paged($pdo, $config, $payload, $sql, $fragment, $bindings);
}

/**
 * GET reads only; writes need setDBFunc and a write-marked query; getDBCust
 * needs the custom flag (off by default).
 */
function ja_check_method_type(string $method, string $type, array $queryDef, string $name): void
{
    if ($method === 'GET') {
        if ($type === 'setDBFunc' || !empty($queryDef['write'])) {
            throw new JaError('query type not allowed', "GET cannot run $type query $name");
        }
        if ($type === 'getDBCust' && empty($queryDef['custom'])) {
            throw new JaError('query type not allowed', "getDBCust refused for $name");
        }
        return;
    }

    if ($type !== 'setDBFunc') {
        throw new JaError('query type not allowed', "$method needs setDBFunc, got $type");
    }
    if (empty($queryDef['write'])) {
        throw new JaError('query type not allowed', "query $name is not marked as a write");
    }
}

/**
 * Validates every filter and builds the SQL fragment for the {filters}
 * marker plus its bound values. Columns come from the query's allowed list
 * and are regex-checked; signs map through JA_SIGN_OPERATORS; every value is
 * bound, never concatenated.
 *
 * @return array{0: string, 1: list<mixed>}
 */
function ja_build_filters(array $queryDef, array $filters, array $config): array
{
    $maxInValues = max(1, (int) ($config['filters']['max_in_values'] ?? 100));
    $allowed = is_array($queryDef['filters'] ?? null) ? $queryDef['filters'] : [];
    $parts = [];
    $values = [];

    foreach ($filters as $filter) {
        if (!is_array($filter)) {
            throw new JaError('invalid filter', 'filter entry is not an object');
        }
        $column = $filter['column'] ?? null;
        $sign = $filter['sign'] ?? null;
        $value = $filter['value'] ?? '';
        $format = $filter['format'] ?? '';

        if (!is_string($column) || !is_string($sign)) {
            throw new JaError('invalid filter', 'column or sign missing');
        }
        if (!in_array($column, $allowed, true) || preg_match('/^[A-Za-z_][A-Za-z0-9_.]*$/', $column) !== 1) {
            throw new JaError('invalid filter', "column $column not allowed");
        }

        $operator = JA_SIGN_OPERATORS[strtolower($sign)] ?? null;
        if ($operator === null) {
            throw new JaError('invalid filter', "sign $sign not allowed");
        }

        if ($operator === 'BETWEEN') {
            if (!is_array($value) || count($value) !== 2) {
                throw new JaError('invalid filter', 'BETWEEN needs exactly 2 values');
            }
            $value = ja_scalar_list(array_values($value));
        } elseif ($operator === 'IN' || $operator === 'NOT IN') {
            if (!is_array($value) || count($value) < 1 || count($value) > $maxInValues) {
                throw new JaError('invalid filter', "IN list must hold 1 to $maxInValues values");
            }
            $value = ja_scalar_list(array_values($value));
        } else {
            if (!is_scalar($value) && $value !== null) {
                throw new JaError('invalid filter', 'value must be scalar');
            }
            $value = [$value];
        }

        $value = ja_format_values($value, $format);

        if ($operator === 'BETWEEN') {
            $parts[] = "$column BETWEEN ? AND ?";
        } elseif ($operator === 'IN' || $operator === 'NOT IN') {
            $parts[] = $column . ' ' . $operator . ' (' . implode(', ', array_fill(0, count($value), '?')) . ')';
        } else {
            $parts[] = "$column $operator ?";
        }
        $values = array_merge($values, $value);
    }

    return [$parts === [] ? '1 = 1' : implode(' AND ', $parts), $values];
}

/**
 * @return list<scalar|null>
 */
function ja_scalar_list(array $values): array
{
    foreach ($values as $value) {
        if (!is_scalar($value) && $value !== null) {
            throw new JaError('invalid filter', 'filter values must be scalar');
        }
    }
    return $values;
}

/**
 * Applies the DATE formatting hint; unknown hints are ignored and never
 * change the operator or the column.
 *
 * @param list<scalar|null> $values
 * @return list<scalar|null>
 */
function ja_format_values(array $values, mixed $format): array
{
    if (!is_string($format) || strtoupper($format) !== 'DATE') {
        return $values;
    }
    foreach ($values as $index => $value) {
        if (is_string($value) || is_int($value)) {
            $timestamp = strtotime((string) $value);
            if ($timestamp !== false) {
                $values[$index] = date('Y-m-d', $timestamp);
            }
        }
    }
    return $values;
}

/**
 * ja_param is a flat list of scalars; a flat object binds as its values in
 * key order (the shape the README examples send). Deeper nesting is refused.
 *
 * @return list<scalar|null>
 */
function ja_normalize_params(mixed $params): array
{
    if (!is_array($params)) {
        throw new JaError('invalid parameter', 'ja_param must be an array');
    }
    $values = [];
    foreach (array_values($params) as $param) {
        if (is_scalar($param) || $param === null) {
            $values[] = $param;
            continue;
        }
        if (is_array($param)) {
            foreach ($param as $item) {
                if (is_array($item)) {
                    throw new JaError('invalid parameter', 'ja_param is nested too deep');
                }
                $values[] = $item;
            }
            continue;
        }
        throw new JaError('invalid parameter', 'ja_param element is not scalar or a flat object');
    }
    return $values;
}

function ja_normalize_filters(mixed $filters): array
{
    if ($filters === null) {
        return [];
    }
    if (!is_array($filters)) {
        throw new JaError('invalid filter', 'ja_filter must be an array');
    }
    return array_values($filters);
}

/**
 * Textual placeholder order decides binding order: parameters bound before
 * the {filters} marker, then the filter values, then the rest.
 */
function ja_merge_bindings(string $originalSql, array $params, array $filterValues): array
{
    $markerPos = strpos($originalSql, '{filters}');
    $before = substr_count($originalSql, '?', 0, $markerPos === false ? 0 : $markerPos);
    return array_merge(array_slice($params, 0, $before), $filterValues, array_slice($params, $before));
}

function ja_open_database(array $host): PDO
{
    $dsn = $host['dsn'] ?? '';
    if (!is_string($dsn) || $dsn === '') {
        throw new JaError('server error', 'host dsn is missing', 500);
    }
    $options = is_array($host['options'] ?? null) ? $host['options'] : [];
    // Test seam (V3Test): a truthy ja_test_counting_pdo marker selects the
    // counting PDO subclass so a test can observe prepared statements and
    // transaction boundaries. Production configs never carry the marker.
    $countingPdo = !empty($options['ja_test_counting_pdo']);
    unset($options['ja_test_counting_pdo']);
    $options[PDO::ATTR_ERRMODE] = PDO::ERRMODE_EXCEPTION;
    $options[PDO::ATTR_DEFAULT_FETCH_MODE] = PDO::FETCH_ASSOC;
    if (!isset($options[PDO::ATTR_EMULATE_PREPARES])) {
        $options[PDO::ATTR_EMULATE_PREPARES] = false;
    }
    try {
        if ($countingPdo && class_exists('JaV3TestCountingPdo')) {
            // PDO has no ATTR_CLASS constant; construct the subclass directly
            // from the same DSN/options so the test can observe statements.
            return new JaV3TestCountingPdo(
                $dsn,
                is_string($host['user'] ?? null) ? $host['user'] : null,
                is_string($host['password'] ?? null) ? $host['password'] : null,
                $options,
            );
        }
        return new PDO($dsn, $host['user'] ?? null, $host['password'] ?? null, $options);
    } catch (PDOException $e) {
        throw new JaError('server error', 'database connection failed: ' . $e->getMessage(), 500);
    }
}

/**
 * Prepares after checking the placeholder count, so a config/client mismatch
 * is a refusal instead of a database error.
 */
function ja_prepare(PDO $pdo, string $sql, array $bindings): PDOStatement
{
    $placeholderCount = substr_count($sql, '?');
    if ($placeholderCount !== count($bindings)) {
        throw new JaError(
            'invalid parameter',
            sprintf('statement needs %d bound values, got %d', $placeholderCount, count($bindings)),
        );
    }
    return $pdo->prepare($sql);
}

/**
 * Decides whether ja_paging requests paged results. On GET every scalar is
 * a query-string string: the client serializes paging: false as
 * ja_paging=false, so the literal string "false" must not be treated as
 * truthy. An array/object is the {page,size} request (ja_paging[page]/
 * ja_paging[size] on GET); real booleans pass through; "true"/"1" enable
 * paging while "false", "0", "" and null disable it. String comparison is
 * case-insensitive.
 */
function ja_paging_requested(mixed $value): bool
{
    if (is_array($value) || is_object($value)) {
        return true;
    }
    if (is_bool($value)) {
        return $value;
    }
    if ($value === null) {
        return false;
    }
    if (is_string($value)) {
        $normalized = strtolower($value);
        return $normalized === 'true' || $normalized === '1';
    }
    return (bool) $value;
}

/**
 * Bounded paging. Everything the client sends lives inside ja_paging: an
 * object (the GET query-string shape ja_paging[page]/ja_paging[size], or the
 * JSON body shape {"page":..,"size":..}) carries the requested page and
 * size, while true/"true"/1 means page 1 at the default size. Unknown or
 * invalid fields fall back to the defaults; the size is capped at
 * paging.max_size and the page at JA_MAX_PAGE. The total comes from COUNT(*)
 * over the same filtered statement, and the page adds LIMIT/OFFSET bindings
 * after the rest.
 */
function ja_run_paged(PDO $pdo, array $config, array $payload, string $sql, string $fragment, array $bindings): array
{
    $paging = is_array($config['paging'] ?? null) ? $config['paging'] : [];
    $defaultSize = max(1, (int) ($paging['default_size'] ?? 20));
    $maxSize = max(1, (int) ($paging['max_size'] ?? 100));

    $requested = $payload['ja_paging'] ?? null;
    if (is_array($requested)) {
        $size = ja_int_param($requested['size'] ?? null, $defaultSize);
        $page = ja_int_param($requested['page'] ?? null, 1);
    } else {
        $size = $defaultSize;
        $page = 1;
    }

    $size = max(1, min($size, $maxSize));
    $page = max(1, min($page, JA_MAX_PAGE));
    $offset = ($page - 1) * $size;

    $withFilters = str_replace('{filters}', $fragment, $sql);

    $countSql = 'SELECT COUNT(*) FROM (' . $withFilters . ') AS ja_count';
    $statement = ja_prepare($pdo, $countSql, $bindings);
    $statement->execute($bindings);
    $total = (int) $statement->fetchColumn();

    $pageSql = 'SELECT * FROM (' . $withFilters . ') AS ja_page LIMIT ? OFFSET ?';
    $pageBindings = array_merge($bindings, [$size, $offset]);
    $statement = ja_prepare($pdo, $pageSql, $pageBindings);
    $statement->execute($pageBindings);

    return [200, [
        'code' => 1,
        'data' => $statement->fetchAll(PDO::FETCH_ASSOC),
        'page' => [
            'page' => $page,
            'size' => $size,
            'total' => $total,
            'total_pages' => (int) ceil($total / $size),
        ],
    ]];
}

function ja_int_param(mixed $value, int $default): int
{
    if (is_int($value)) {
        return $value;
    }
    if (is_string($value) && preg_match('/^\d+$/', $value) === 1) {
        return (int) $value;
    }
    return $default;
}
