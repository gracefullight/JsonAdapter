<?php

declare(strict_types=1);

/**
 * The shared query manifest (docs/backend-contract.md B.3.2): one neutral
 * JSON file whose `queries` object holds the v3 definitions every adapter
 * can load. PHP points at it with `v3.manifest` (a filesystem path); the
 * file holds no secrets — connections are named, and the adapter keeps its
 * connection strings and credentials in config.php as today.
 *
 * ja_v3_manifest() is the single reading of the file, shared by the request
 * path (ja_v3_query_definition) and the configuration check, so the two
 * cannot drift. It returns array{queries: array, problem: ?string}:
 *
 * - no manifest configured: queries [], problem null (exactly as before);
 * - configured but missing/unparsable: queries [], problem set — the check
 *   reports it and manifest queries stay unavailable, inline ones keep
 *   serving;
 * - parsable: the queries object as declared. A definition that is not an
 *   object, or a field of the wrong shape, reaches the ordinary per-query
 *   rules through the same helpers the inline path uses (a non-array
 *   `params` reads as empty, a fractional `timeout` reads as invalid in the
 *   check), so a broken manifest query answers its existing 500 instead of
 *   silently running something else. The optional `param_types` / `row`
 *   type hints are generator-only and ignored here.
 */

/**
 * The configured manifest path (`v3.manifest`), or null when unset.
 */
function ja_v3_manifest_path(array $config): ?string
{
    $v3 = is_array($config['v3'] ?? null) ? $config['v3'] : [];
    $path = $v3['manifest'] ?? null;
    return is_string($path) && $path !== '' ? $path : null;
}

/**
 * Reads the configured manifest once. The result is not cached across
 * requests: PHP re-reads config.php per request, and the manifest follows
 * the same cadence (contract B.3.2).
 *
 * @return array{queries: array<string, mixed>, problem: ?string}
 */
function ja_v3_manifest(array $config): array
{
    $path = ja_v3_manifest_path($config);
    if ($path === null) {
        return ['queries' => [], 'problem' => null];
    }
    if (!is_file($path) || !is_readable($path)) {
        return ['queries' => [], 'problem' => "the configured query manifest ($path) could not be read."];
    }
    $raw = file_get_contents($path);
    if ($raw === false) {
        return ['queries' => [], 'problem' => "the configured query manifest ($path) could not be read."];
    }
    $decoded = json_decode($raw, true);
    if (!is_array($decoded) || !is_array($decoded['queries'] ?? null)) {
        return ['queries' => [], 'problem' => "the configured query manifest ($path) is not valid JSON with a queries object."];
    }
    $queries = [];
    foreach ($decoded['queries'] as $name => $queryDef) {
        $queries[(string) $name] = $queryDef;
    }
    return ['queries' => $queries, 'problem' => null];
}

/**
 * The v3 queries merged from both sources is NOT how lookup works (a name
 * in both is a configuration error, contract B.3.2); this reports whether
 * a name is declared in both places.
 */
function ja_v3_manifest_duplicate(array $inlineQueries, array $manifestQueries, string $name): bool
{
    return array_key_exists($name, $inlineQueries) && array_key_exists($name, $manifestQueries);
}
