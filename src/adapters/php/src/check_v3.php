<?php

declare(strict_types=1);

require_once __DIR__ . '/http.php';
require_once __DIR__ . '/database.php';
require_once __DIR__ . '/manifest.php';
require_once __DIR__ . '/query_v3.php';

/**
 * The v3 configuration check (docs/backend-contract.md, Part B "configuration
 * check"): validates every v3 query definition ahead of requests and returns
 * the complete list of problems — one plain sentence per problem, prefixed
 * with the query name — instead of reporting the first failure at request
 * time. The request path is unchanged: ja_v3_bind_params() and friends keep
 * refusing the same broken query with the same 500; this routine only
 * reports the same problems earlier (the PHP command-line check script).
 *
 * The declaration helpers below (ja_v3_declared_params and friends) are the
 * single reading of the params / server_params / array_params lists, shared
 * with ja_v3_bind_params() so the two cannot drift. The keyset reading
 * (ja_v3_keyset_problems) likewise mirrors ja_v3_keyset_columns() in
 * query_v3.php, the request path's own validation.
 */

/**
 * The client parameter names a query declares, in declaration order.
 *
 * @return list<string>
 */
function ja_v3_declared_params(array $queryDef): array
{
    $declared = is_array($queryDef['params'] ?? null) ? $queryDef['params'] : [];
    return array_values(array_filter($declared, 'is_string'));
}

/**
 * The server parameter names a query declares, in declaration order.
 *
 * @return list<string>
 */
function ja_v3_declared_server_params(array $queryDef): array
{
    $declared = is_array($queryDef['server_params'] ?? null) ? $queryDef['server_params'] : [];
    return array_values(array_filter($declared, 'is_string'));
}

/**
 * The array parameter names a query declares, in declaration order.
 *
 * @return list<string>
 */
function ja_v3_declared_array_params(array $queryDef): array
{
    $declared = is_array($queryDef['array_params'] ?? null) ? $queryDef['array_params'] : [];
    return array_values(array_filter($declared, 'is_string'));
}

/**
 * The distinct :name placeholders of a statement, in first-use order. A
 * double colon is a cast (PostgreSQL `::text`), not a parameter: the
 * negative lookbehind keeps it out, exactly as the engines do
 * (QueryEngineV3 in .NET, V3Engine in JSP, JaV3SqlPlaceholders in Classic
 * ASP). PDO itself also treats `::` as a cast on the PostgreSQL driver.
 *
 * @return list<string>
 */
function ja_v3_sql_placeholders(string $sql): array
{
    preg_match_all('/(?<!:):([A-Za-z_][A-Za-z0-9_]*)/', $sql, $matches);
    return array_values(array_unique($matches[1]));
}

/**
 * The configuration problems of one query's `keyset` declaration (contract
 * B.3/B.6): a read-only declaration of 1 to 3 {column, order} entries, each
 * column matching the filter identifier pattern, no column repeated, order
 * asc|desc. The columns must be NOT NULL and together identify a row
 * uniquely (end with a unique key) — a schema requirement the check cannot
 * see, documented wherever a keyset is declared.
 *
 * @return list<string> plain sentences, without the query-name prefix
 */
function ja_v3_keyset_problems(array $queryDef, ?string $kind): array
{
    if (!array_key_exists('keyset', $queryDef)) {
        return [];
    }
    if ($kind === 'write') {
        return ['a write query must not declare a keyset.'];
    }
    $declared = $queryDef['keyset'];
    if (!is_array($declared) || !array_is_list($declared) || count($declared) < 1 || count($declared) > 3) {
        return ['the keyset must declare 1 to 3 columns.'];
    }
    $problems = [];
    $seen = [];
    foreach ($declared as $entry) {
        if (!is_array($entry) || array_is_list($entry)) {
            $problems[] = 'each keyset entry must be an object with a column and an order.';
            continue;
        }
        $column = $entry['column'] ?? null;
        if (!is_string($column) || preg_match(JA_V3_COLUMN_PATTERN, $column) !== 1) {
            $problems[] = 'a keyset column is not a valid identifier.';
            continue;
        }
        if (isset($seen[$column])) {
            $problems[] = "keyset column $column is repeated.";
        }
        $seen[$column] = true;
        $order = $entry['order'] ?? null;
        if ($order !== 'asc' && $order !== 'desc') {
            $problems[] = "keyset column $column must declare order asc or desc.";
        }
    }
    return $problems;
}

/**
 * True when a declared parameter name collides with a name the engine
 * generates itself: the filter bindings (`ja_f0`, `ja_f1`, … — plus their
 * BETWEEN/IN splits `ja_f0a`/`ja_f0b`/`ja_f0_0`), the paging bindings
 * (`ja_limit`, `ja_offset`) and the array-expansion bindings (`ja_a1_0`,
 * …). Binding by that name would silently overwrite the generated value, so
 * the check reports it instead — the same names QueryEngineV3 refuses when
 * a filtered read carries one (a client key starting with `ja_f`) and the
 * paging bindings the engines add under those two exact names.
 */
function ja_v3_param_name_reserved(string $name): bool
{
    if ($name === 'ja_limit' || $name === 'ja_offset') {
        return true;
    }
    // ja_f<digits>[a|b|_<digits>], ja_a<digits>_<digits> and the keyset
    // cursor bindings ja_k<digits>_<digits> (contract B.6).
    return preg_match('/^ja_f\d+(?:[ab]|_\d+)?$/', $name) === 1
        || preg_match('/^ja_a\d+_\d+$/', $name) === 1
        || preg_match('/^ja_k\d+_\d+$/', $name) === 1;
}

/**
 * The complete list of v3 configuration problems: one plain sentence each,
 * prefixed with the query name (`<name>: <sentence>`); connection problems
 * name the connection instead (`connection <name>: …`); the paging dialect
 * problem carries no prefix. An empty list means the configuration is valid.
 *
 * @return list<string>
 */
function ja_v3_check_config(array $config): array
{
    $problems = [];
    $hosts = is_array($config['hosts'] ?? null) ? $config['hosts'] : [];
    $queries = is_array($config['v3']['queries'] ?? null) ? $config['v3']['queries'] : [];

    // The shared query manifest (contract B.3.2): a missing or unparsable
    // manifest is reported (inline queries are still checked and still
    // serve); manifest queries are checked with the same rules as inline
    // ones; a name declared in both places is reported once here and is
    // skipped below, so it is not double-reported as two definitions.
    $manifest = ja_v3_manifest($config);
    if ($manifest['problem'] !== null) {
        $problems[] = $manifest['problem'];
    }
    $manifestQueries = $manifest['queries'];
    foreach ($queries as $name => $_def) {
        if (array_key_exists((string) $name, $manifestQueries)) {
            $problems[] = (string) $name . ': the query is declared both inline and in the query manifest.';
        }
    }
    $allQueries = $queries;
    foreach ($manifestQueries as $name => $queryDef) {
        if (!array_key_exists((string) $name, $allQueries)) {
            $allQueries[(string) $name] = $queryDef;
        }
    }
    $queries = $allQueries;

    // A configured idempotency table name must be a plain or
    // schema-qualified identifier (the rule ja_v3_idempotency_table applies
    // at request time); an unset one is fine (keyed writes then refuse 400).
    foreach ($hosts as $connectionName => $host) {
        if (!is_array($host)) {
            continue;
        }
        $table = $host['idempotency_table'] ?? null;
        if ($table !== null && $table !== '' && (!is_string($table) || preg_match('/^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$/', $table) !== 1)) {
            $problems[] = "connection $connectionName: the configured idempotency table name is not a valid identifier.";
        }
    }

    // Upload tracking (contract B.9.1): the configured table name must be a
    // plain or schema-qualified identifier (the rule ja_v3_upload_tracking
    // applies at request time), its connection must exist, and ttl_hours
    // must be a positive number when set. Unset tracking is fine.
    $tracking = $config['uploads']['tracking'] ?? null;
    if (is_array($tracking)) {
        $trackingTable = $tracking['table'] ?? null;
        if (!is_string($trackingTable) || $trackingTable === '' || preg_match('/^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$/', $trackingTable) !== 1) {
            $problems[] = 'the configured uploads tracking table name is not a valid identifier.';
        }
        $trackingConnection = $tracking['connection'] ?? null;
        if (!is_string($trackingConnection) || $trackingConnection === '' || !is_array($hosts[$trackingConnection] ?? null)) {
            $problems[] = 'the uploads tracking connection it names does not exist.';
        }
        $ttl = $tracking['ttl_hours'] ?? null;
        if ($ttl !== null && (!is_numeric($ttl) || (float) $ttl <= 0)) {
            $problems[] = 'the configured uploads tracking ttl_hours must be a positive number.';
        }
    }

    // Query time limits (contract B.3.1): the adapter-wide default and every
    // per-query `timeout` must be positive integers in whole seconds when
    // set. PHP enforces a limit only on pgsql, mysql (SELECTs) and sqlsrv;
    // on sqlite and every other driver the check says the limit is NOT
    // enforced, so a site never believes a limit holds where it does not.
    $defaultTimeout = $config['v3']['query_timeout'] ?? null;
    if ($defaultTimeout !== null && ja_v3_timeout_value($defaultTimeout) === null) {
        $problems[] = 'the configured default query timeout (v3.query_timeout) must be a positive integer in whole seconds.';
    }
    $defaultTimeoutSeconds = ja_v3_timeout_value($defaultTimeout);
    foreach ($queries as $name => $queryDef) {
        if (!is_array($queryDef)) {
            continue;
        }
        $effective = ja_v3_timeout_value($queryDef['timeout'] ?? null) ?? $defaultTimeoutSeconds;
        $timeout = $queryDef['timeout'] ?? null;
        if ($timeout !== null && ja_v3_timeout_value($timeout) === null) {
            $problems[] = (string) $name . ': timeout must be a positive integer in whole seconds.';
        }
        if ($effective !== null) {
            $connection = $queryDef['connection'] ?? null;
            $dsn = is_string($connection) && is_array($hosts[$connection] ?? null) ? ($hosts[$connection]['dsn'] ?? '') : '';
            $driver = is_string($dsn) && str_contains($dsn, ':') ? strtolower(trim(explode(':', $dsn, 2)[0])) : '';
            if ($driver !== '' && !ja_v3_timeout_supported_driver($driver)) {
                $problems[] = (string) $name . ": timeout is not enforced on the $driver PDO driver (only pgsql, mysql SELECTs and sqlsrv enforce a limit).";
            }
        }
    }

    // The paging dialect (an adapter that has one: .NET Paging.Dialect,
    // Classic ASP paging.dialect) must name a known dialect; PHP pages with
    // LIMIT/OFFSET only, so a `dialect` key here is not read. The check is
    // written for adapters that carry the setting.
    $dialect = $config['paging']['dialect'] ?? null;
    if ($dialect !== null && $dialect !== '' && !in_array(strtolower(trim((string) $dialect)), ['limit', 'offset_fetch'], true)) {
        $problems[] = 'the configured paging dialect "' . (string) $dialect . '" is not valid; use "limit" or "offset_fetch".';
    }

    foreach ($queries as $name => $queryDef) {
        $name = (string) $name;
        if (!is_array($queryDef)) {
            $problems[] = "$name: the query definition is not an object.";
            continue;
        }
        $kind = $queryDef['kind'] ?? null;
        if ($kind !== 'read' && $kind !== 'write') {
            $problems[] = "$name: kind must be read or write.";
        }
        $sql = $queryDef['sql'] ?? null;
        $hasSql = is_string($sql) && $sql !== '';
        if (!$hasSql) {
            $problems[] = "$name: sql is missing or empty.";
        }
        $connection = $queryDef['connection'] ?? null;
        if (!is_string($connection) || $connection === '' || !is_array($hosts[$connection] ?? null)) {
            $problems[] = "$name: the connection it names does not exist.";
        }

        $declared = ja_v3_declared_params($queryDef);
        $serverDeclared = ja_v3_declared_server_params($queryDef);
        $arrayDeclared = ja_v3_declared_array_params($queryDef);
        foreach ($serverDeclared as $parameter) {
            if (in_array($parameter, $declared, true)) {
                $problems[] = "$name: server parameter $parameter is also declared as a client parameter.";
            }
        }
        foreach ($arrayDeclared as $parameter) {
            if (!in_array($parameter, $declared, true)) {
                $problems[] = "$name: array parameter $parameter is not a declared client parameter.";
            } elseif (in_array($parameter, $serverDeclared, true)) {
                $problems[] = "$name: array parameter $parameter is also declared as a server parameter.";
            }
        }
        foreach (array_merge($declared, $serverDeclared) as $parameter) {
            if (ja_v3_param_name_reserved($parameter)) {
                $problems[] = "$name: parameter $parameter collides with a name the engine generates.";
            }
        }

        $filters = is_array($queryDef['filters'] ?? null) ? array_values(array_filter($queryDef['filters'], 'is_string')) : [];
        $markerCount = $hasSql ? substr_count((string) $sql, '{filters}') : 0;
        if ($kind === 'write' && $markerCount > 0) {
            $problems[] = "$name: a write query must not contain a {filters} marker.";
        }
        if ($kind === 'read') {
            if ($filters !== [] && $markerCount !== 1) {
                $problems[] = "$name: a read that lists filter columns must contain exactly one {filters} marker.";
            }
            if ($markerCount > 0 && $filters === []) {
                $problems[] = "$name: a read with a {filters} marker must list at least one filter column.";
            }
        }
        foreach ($filters as $column) {
            if (preg_match(JA_V3_COLUMN_PATTERN, $column) !== 1) {
                $problems[] = "$name: filter column $column is not a valid identifier.";
            }
        }
        foreach (ja_v3_keyset_problems($queryDef, is_string($kind) ? $kind : null) as $problem) {
            $problems[] = "$name: $problem";
        }

        if ($hasSql) {
            $placeholders = ja_v3_sql_placeholders((string) $sql);
            foreach ($placeholders as $placeholder) {
                if (!in_array($placeholder, $declared, true) && !in_array($placeholder, $serverDeclared, true)) {
                    $problems[] = "$name: placeholder :$placeholder is not declared.";
                }
            }
            foreach (array_merge($declared, $serverDeclared) as $parameter) {
                if (!in_array($parameter, $placeholders, true)) {
                    $problems[] = "$name: declared parameter $parameter is not used in the sql.";
                }
            }
        }
    }

    return $problems;
}
