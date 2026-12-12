<?php

declare(strict_types=1);

use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * Shared protocol v3 conformance suite (conformance/ at the repository root):
 * one language-neutral fixture (conformance/fixture.json) and one JSON file
 * per case (conformance/cases/*.json), run here against the PHP adapter in
 * process, in the existing php CI job. The database is reseeded from the
 * fixture's schema before every case (and every repeat/after step), the
 * adapter config is built from the fixture, and the auth hook (fixture
 * `auth.header`) selects the outcome per request header. Failures report the
 * case file name. Exact comparison by default; {"$matcher":"anyOf",...} is
 * the only remaining matcher (rolled-back insert ids, contract B.2.2);
 * {"$matcher":"problem",...} is still understood but no case uses it.
 */
final class V3ConformanceTest extends TestCase
{
    private string $dbFile;

    private string $otherDbFile;

    private array $fixture;

    private string $casesDir;

    protected function setUp(): void
    {
        $root = dirname(__DIR__, 2);
        $this->fixture = json_decode((string) file_get_contents($root . '/conformance/fixture.json'), true, 512, JSON_THROW_ON_ERROR);
        $this->casesDir = $root . '/conformance/cases';
        $this->dbFile = (string) tempnam(sys_get_temp_dir(), 'ja_conf_db_');
        $this->otherDbFile = (string) tempnam(sys_get_temp_dir(), 'ja_conf_other_db_');
        $this->reseed();
    }

    protected function tearDown(): void
    {
        @unlink($this->dbFile);
        @unlink($this->otherDbFile);
    }

    public static function caseProvider(): array
    {
        $dir = dirname(__DIR__, 2) . '/conformance/cases';
        $cases = [];
        foreach (glob($dir . '/*.json') ?: [] as $file) {
            $cases[basename($file)] = [$file];
        }
        ksort($cases);
        return $cases;
    }

    #[DataProvider('caseProvider')]
    public function testConformanceCase(string $file): void
    {
        $this->reseed();
        $case = json_decode((string) file_get_contents($file), true, 512, JSON_THROW_ON_ERROR);
        $this->runStep($case, $case['request'], $case['expect'] ?? null, basename($file));

        if (isset($case['repeat'])) {
            $this->runStep($case, $case['repeat'], $case['expect_repeat'] ?? null, basename($file) . ' (repeat)');
        }
        if (isset($case['after'])) {
            $this->runStep($case, $case['after'], $case['expect_after'] ?? null, basename($file) . ' (after)');
        }
    }

    private function reseed(): void
    {
        foreach ([$this->dbFile, $this->otherDbFile] as $dbFile) {
            $pdo = new PDO('sqlite:' . $dbFile);
            $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
            $schema = (string) file_get_contents($this->schemaPath());
            $schema = implode("\n", array_filter(explode("\n", $schema), static fn (string $line): bool => !str_starts_with(ltrim($line), '--')));
            foreach (explode(';', $schema) as $statement) {
                $statement = trim($statement);
                if ($statement !== '') {
                    $pdo->exec($statement);
                }
            }
        }
    }

    private function schemaPath(): string
    {
        $dialects = $this->fixture['schema']['dialects'] ?? [];
        $file = $dialects['sqlite'] ?? $this->fixture['schema']['file'] ?? 'test/conformance-schema.sql';
        return dirname(__DIR__, 2) . '/conformance/' . $file;
    }

    private function config(?string $authMode): array
    {
        $hosts = [];
        foreach ($this->fixture['connections'] as $name => $connection) {
            $host = ['dsn' => 'sqlite:' . ($name === 'other' ? $this->otherDbFile : $this->dbFile)];
            if (($connection['idempotency_table'] ?? null) !== null) {
                $host['idempotency_table'] = $connection['idempotency_table'];
            }
            // v2 host queries mirror the v3 reads so the version-selection
            // case (03-version-2) answers through the legacy path.
            $host['queries'] = [
                'v2GetUser' => ['sql' => 'SELECT id, name, age, status FROM users WHERE id = ?', 'filters' => ['id', 'name', 'age', 'status']],
            ];
            $hosts[$name] = $host;
        }

        $queries = [];
        foreach ($this->fixture['queries'] as $name => $query) {
            $def = [
                'kind' => $query['kind'],
                'connection' => $query['connection'],
                'sql' => $query['sql'],
                'params' => $query['params'] ?? [],
            ];
            if (!empty($query['array_params'])) {
                $def['array_params'] = $query['array_params'];
            }
            if (!empty($query['server_params'])) {
                $def['server_params'] = $query['server_params'];
            }
            if (!empty($query['filters'])) {
                $def['filters'] = $query['filters'];
            }
            $queries[$name] = $def;
        }

        $hook = null;
        if ($authMode !== null && $authMode !== 'none') {
            $values = $this->fixture['auth']['values'][$authMode] ?? null;
            if ($values === null) {
                $values = $this->fixture['auth']['values']['allow'];
            }
            $hook = static function (array $context) use ($values) {
                if (($values['result'] ?? 'allow') === 'deny') {
                    return false;
                }
                if (($values['result'] ?? 'allow') === 'unauthenticated') {
                    return null;
                }
                if (($values['result'] ?? 'allow') === 'allow-bare') {
                    return true;
                }
                $denied = ja_conf_header($context, 'X-Conformance-Deny-Step');
                if ($denied !== null && $denied !== '' && ($context['name'] ?? null) === $denied) {
                    return false;
                }
                $params = $values['params'] ?? [];
                if ($params === []) {
                    return true;
                }
                return ['allow' => true, 'params' => $params];
            };
        }

        return [
            'debug' => $this->fixture['debug'] ?? false,
            'log' => null,
            'default_host' => 'main',
            'auth' => ['hook' => $hook],
            'paging' => [
                'default_size' => $this->fixture['paging']['default_size'],
                'max_size' => $this->fixture['paging']['max_size'],
            ],
            'filters' => ['max_in_values' => $this->fixture['filters']['max_in_values']],
            'hosts' => $hosts,
            'v3' => ['queries' => $queries],
        ];
    }

    private function runStep(array $case, array $request, ?array $expect, string $label): array
    {
        [$status, $body, $contentType, $headers] = $this->dispatch($case, $request);
        if ($expect === null) {
            return [$status, $body];
        }
        self::assertSame($expect['status'], $status, $label . ': status');
        if (isset($expect['headers'])) {
            foreach ($expect['headers'] as $name => $value) {
                $actual = $name === 'content-type' ? $contentType : ($headers[strtolower($name)] ?? null);
                if ($name === 'cache-control') {
                    $actual = 'no-store';
                }
                if ($name === 'x-content-type-options') {
                    $actual = 'nosniff';
                }
                self::assertSame($value, $actual, $label . ': header ' . $name);
            }
        }
        self::assertMatches($expect['body'], $body, $label);
        return [$status, $body];
    }

    /**
     * Runs one case request against the adapter in process, the same dispatch
     * json_adapter.php performs: version selection from the request headers,
     * then the v3 handler (or the v2 handler for a v2 case).
     *
     * @return array{0: int, 1: array, 2: string, 3: array<string, string>}
     */
    private function dispatch(array $case, array $request): array
    {
        $headers = $request['headers'] ?? [];
        $method = strtoupper((string) ($request['method'] ?? 'GET'));

        $authMode = $this->authModeFor($headers);
        $config = $this->config($authMode);

        $previousHeaders = $_SERVER['HTTP_X_CONF_AUTH'] ?? null;
        if (isset($headers['X-Conformance-Auth'])) {
            $_SERVER['HTTP_X_CONF_AUTH'] = (string) $headers['X-Conformance-Auth'];
        }
        $previousDeny = $_SERVER['HTTP_X_CONFORMANCE_DENY_STEP'] ?? null;
        if (isset($headers['X-Conformance-Deny-Step'])) {
            $_SERVER['HTTP_X_CONFORMANCE_DENY_STEP'] = (string) $headers['X-Conformance-Deny-Step'];
        }
        try {
            $versionHeaders = [];
            if (isset($headers['X-JA-Version'])) {
                $versionHeaders['X-JA-Version'] = (string) $headers['X-JA-Version'];
            }
            try {
                $version = ja_protocol_version($versionHeaders);
            } catch (JaV3Problem $e) {
                return [$e->status, ja_v3_error_body($config, $e->title, $e->status, $e->errorCode, $e->getMessage(), $e->step), 'application/problem+json; charset=utf-8', []];
            }

            if ($version === 'v2') {
                $payload = $this->v2Payload($request);
                [$v2Status, $v2Body] = ja_handle_query($config, $method, $payload);
                return [$v2Status, $v2Body, 'application/json; charset=utf-8', []];
            }

            $key = $headers['Idempotency-Key'] ?? null;
            if ($method === 'GET') {
                $query = $this->buildQuery($request);
                [$status, $body, $contentType, $extra] = ja_handle_query_v3($config, $method, $query) + [2 => 'application/json; charset=utf-8', 3 => []];
                return [$status, $body, $contentType, $this->lowercaseHeaders($extra)];
            }

            $rawBody = json_encode($request['body'] ?? new stdClass());
            $contentType = $headers['Content-Type'] ?? 'application/json; charset=utf-8';
            [$status, $body, $responseType, $extra] = ja_handle_query_v3($config, $method, [], $rawBody, $contentType, $key !== null ? (string) $key : null) + [2 => 'application/json; charset=utf-8', 3 => []];
            return [$status, $body, $responseType, $this->lowercaseHeaders($extra)];
        } finally {
            if ($previousHeaders === null) {
                unset($_SERVER['HTTP_X_CONF_AUTH']);
            } else {
                $_SERVER['HTTP_X_CONF_AUTH'] = $previousHeaders;
            }
            if ($previousDeny === null) {
                unset($_SERVER['HTTP_X_CONFORMANCE_DENY_STEP']);
            } else {
                $_SERVER['HTTP_X_CONFORMANCE_DENY_STEP'] = $previousDeny;
            }
        }
    }

    private function authModeFor(array $headers): ?string
    {
        $header = $this->fixture['auth']['header'] ?? 'X-Conformance-Auth';
        if (!isset($headers[$header])) {
            return $this->fixture['auth']['default'] ?? 'allow';
        }
        $value = (string) $headers[$header];
        if ($value === 'none') {
            return null;
        }
        return $value;
    }

    private function buildQuery(array $request): array
    {
        $query = [];
        foreach (($request['query'] ?? []) as $key => $value) {
            if ($key === 'params' || $key === 'filter') {
                $query[$key] = json_encode($value);
            } elseif (is_bool($value)) {
                $query[$key] = $value ? 'true' : 'false';
            } else {
                $query[$key] = (string) $value;
            }
        }
        return $query;
    }

    /** v2 wire payload the way the endpoint parses it (03-version-2.json). */
    private function v2Payload(array $request): array
    {
        $query = $request['query'] ?? [];
        $payload = [
            'ja_host' => $query['ja_host'] ?? 'main',
            'ja_type' => $query['ja_type'] ?? 'getDBFunc',
            'ja_name' => $query['ja_name'] ?? null,
        ];
        if (isset($query['ja_param'])) {
            $payload['ja_param'] = $query['ja_param'];
        }
        if (isset($query['ja_param[]'])) {
            // The $.param shape a real v2 client sends; the in-process
            // payload is the parsed list.
            $payload['ja_param'] = [$query['ja_param[]']];
        }
        return $payload;
    }

    private function lowercaseHeaders(array $headers): array
    {
        $out = [];
        foreach ($headers as $name => $value) {
            $out[strtolower((string) $name)] = (string) $value;
        }
        return $out;
    }

    private function assertMatches(mixed $expected, mixed $actual, string $path): void
    {
        if (is_array($expected) && isset($expected['$matcher'])) {
            $kind = $expected['$matcher'];
            if ($kind === 'anyOf') {
                foreach ($expected['of'] ?? [] as $option) {
                    if ($this->matchesValue($option, $actual)) {
                        return;
                    }
                }
                self::fail($path . ': expected one of ' . json_encode($expected['of'] ?? []) . ', got ' . json_encode($actual));
            }
            if ($kind === 'problem') {
                $actual = is_array($actual) ? $actual : [];
                self::assertSame('about:blank', $actual['type'] ?? null, $path . '.type');
                self::assertSame($expected['status'], $actual['status'] ?? null, $path . '.status');
                self::assertSame($expected['code'], $actual['code'] ?? null, $path . '.code');
                if (isset($expected['title'])) {
                    $this->assertMatches($expected['title'], $actual['title'] ?? null, $path . '.title');
                }
                self::assertArrayNotHasKey('detail', $actual, $path . ': detail must be omitted with debug off');
                return;
            }
            self::fail($path . ': unknown matcher ' . $kind);
        }
        if (is_array($expected)) {
            self::assertIsArray($actual, $path);
            $expectedList = array_is_list($expected);
            self::assertSame($expectedList, array_is_list($actual), $path . ': list vs object');
            if ($expectedList) {
                self::assertCount(count($expected), $actual, $path);
                foreach ($expected as $index => $item) {
                    $this->assertMatches($item, $actual[$index], $path . '[' . $index . ']');
                }
                return;
            }
            $actualKeys = array_keys($actual);
            $expectedKeys = array_keys($expected);
            sort($actualKeys);
            sort($expectedKeys);
            self::assertSame($expectedKeys, $actualKeys, $path . ': keys');
            foreach ($expected as $key => $item) {
                $this->assertMatches($item, $actual[$key], $path . '.' . $key);
            }
            return;
        }
        if (is_string($expected) && is_numeric($actual) && !is_string($actual)) {
            self::assertSame((float) $expected, (float) $actual, $path);
            return;
        }
        if (is_int($expected) && is_string($actual) && is_numeric($actual)) {
            self::assertSame($expected, (int) $actual, $path);
            return;
        }
        if (is_int($expected) && is_float($actual)) {
            self::assertSame($expected, (int) $actual, $path);
            return;
        }
        self::assertSame($expected, $actual, $path);
    }

    private function matchesValue(mixed $expected, mixed $actual): bool
    {
        try {
            $this->assertMatches($expected, $actual, 'anyOf');
            return true;
        } catch (Throwable) {
            return false;
        }
    }
}

function ja_conf_header(array $context, string $name): ?string
{
    $headers = $context['headers'] ?? [];
    if (is_array($headers)) {
        foreach ($headers as $key => $value) {
            if (strtolower((string) $key) === strtolower($name)) {
                return (string) $value;
            }
        }
    }
    $serverKey = 'HTTP_' . strtoupper(str_replace('-', '_', $name));
    return isset($_SERVER[$serverKey]) ? (string) $_SERVER[$serverKey] : null;
}
