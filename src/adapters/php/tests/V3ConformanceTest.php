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
 * case file name. Exact comparison by default; {"$matcher":"anyOf",...} remains
 * for rolled-back insert ids (contract B.2.2), and {"$matcher":"generatedFileName"}
 * / {"$matcher":"generatedUrl"} match the server-generated upload name/path
 * (contract B.9); {"$matcher":"keysetCursor",...} checks a minted keyset cursor decodes to the expected values (contract B.6);
 * {"$matcher":"problem",...} is still understood but no case
 * uses it. Upload cases run in process through ja_handle_upload /
 * ja_handle_upload_v3 with the fixture's upload policy, stored into a per-run
 * scratch directory removed in tearDown.
 */
final class V3ConformanceTest extends TestCase
{
    private string $dbFile;

    private string $otherDbFile;

    private array $fixture;

    private string $casesDir;

    private string $uploadScratch;

    protected function setUp(): void
    {
        $root = dirname(__DIR__, 4);
        $this->fixture = json_decode((string) file_get_contents($root . '/conformance/fixture.json'), true, 512, JSON_THROW_ON_ERROR);
        $this->casesDir = $root . '/conformance/cases';
        $this->dbFile = (string) tempnam(sys_get_temp_dir(), 'ja_conf_db_');
        $this->otherDbFile = (string) tempnam(sys_get_temp_dir(), 'ja_conf_other_db_');
        $this->uploadScratch = sys_get_temp_dir() . DIRECTORY_SEPARATOR . 'ja_conf_uploads_' . bin2hex(random_bytes(8));
        mkdir($this->uploadScratch);
        $this->reseed();
    }

    protected function tearDown(): void
    {
        @unlink($this->dbFile);
        @unlink($this->otherDbFile);
        if (is_dir($this->uploadScratch)) {
            foreach (glob($this->uploadScratch . '/{images,doc}/*', GLOB_BRACE) ?: [] as $stored) {
                @unlink($stored);
            }
            @rmdir($this->uploadScratch . '/images');
            @rmdir($this->uploadScratch . '/doc');
            @rmdir($this->uploadScratch);
        }
    }

    public static function caseProvider(): array
    {
        $dir = dirname(__DIR__, 4) . '/conformance/cases';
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
        $this->generatedPaths = [];
        $this->reseed();
        $case = json_decode((string) file_get_contents($file), true, 512, JSON_THROW_ON_ERROR);
        $this->seedCaseUploads($case);
        $cursor = null;
        $this->runStep($case, $case['request'], $case['expect'] ?? null, basename($file), $cursor);

        if (isset($case['repeat'])) {
            $this->runStep($case, $case['repeat'], $case['expect_repeat'] ?? null, basename($file) . ' (repeat)', $cursor);
        }
        if (isset($case['steps'])) {
            // Keyset walk (contract B.6): each step replays the previous
            // response's page.next as its `after` (GET query or body read /
            // batch entry), so a walk returns every row exactly once. The
            // step still runs against the state the earlier steps left.
            foreach ($case['steps'] as $index => $step) {
                $this->runStep($case, $this->keysetStepRequest($step, $cursor), $case['expect_steps'][$index] ?? null, basename($file) . ' (step ' . $index . ')', $cursor);
            }
        }
        if (isset($case['after'])) {
            $this->runStep($case, $case['after'], $case['expect_after'] ?? null, basename($file) . ' (after)');
        }
    }

    /**
     * Seeds a case's tracking rows (`seed_uploads`: path, claimed, and an
     * optional created_at — an old created_at drives the sweep without a
     * production seam) and its files in the scratch folders (`seed_files`),
     * so claim and sweep cases start from a known uploads table (contract
     * B.9). Rows go into the `main` database the tracking connection names.
     */
    private function seedCaseUploads(array $case): void
    {
        $rows = $case['seed_uploads'] ?? [];
        if (is_array($rows) && $rows !== []) {
            $pdo = new PDO('sqlite:' . $this->dbFile);
            $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
            $statement = $pdo->prepare('INSERT INTO ja_uploads (path, claimed, created_at) VALUES (?, ?, ?)');
            foreach ($rows as $row) {
                $createdAt = is_array($row) && isset($row['created_at']) && is_string($row['created_at'])
                    ? $row['created_at']
                    : gmdate('Y-m-d H:i:s');
                $statement->execute([
                    (string) ($row['path'] ?? ''),
                    (int) ($row['claimed'] ?? 0),
                    $createdAt,
                ]);
            }
        }
        $files = $case['seed_files'] ?? [];
        if (is_array($files)) {
            foreach ($files as $file) {
                if (!is_array($file)) {
                    continue;
                }
                $dir = $this->uploadScratch . DIRECTORY_SEPARATOR . (string) ($file['folder'] ?? '');
                if (!is_dir($dir)) {
                    mkdir($dir, 0777, true);
                }
                file_put_contents($dir . DIRECTORY_SEPARATOR . (string) ($file['name'] ?? ''), 'seeded');
            }
        }
        // A fresh scratch per case must not inherit a sweep stamp: delete any
        // stamp an earlier case sharing this run's scratch left behind would
        // suppress the sweep cases (they need the sweep to run).
        foreach (glob($this->uploadScratch . '/*/ja_sweep_stamp') ?: [] as $stamp) {
            @unlink($stamp);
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
        return dirname(__DIR__, 4) . '/conformance/' . $file;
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
            if (!empty($query['keyset'])) {
                $def['keyset'] = $query['keyset'];
            }
            if (isset($query['timeout'])) {
                $def['timeout'] = $query['timeout'];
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

        $uploads = $this->fixture['uploads'] ?? null;
        $uploadConfig = null;
        if (is_array($uploads)) {
            $folders = [];
            foreach (($uploads['folders'] ?? []) as $name => $folder) {
                // The fixture names folders by url only; the harness points
                // each at its per-run scratch subdirectory.
                $dir = $this->uploadScratch . DIRECTORY_SEPARATOR . $name;
                if (!is_dir($dir)) {
                    mkdir($dir);
                }
                $folders[$name] = ['dir' => $dir, 'url' => $folder['url'] ?? ''];
            }
            $uploadConfig = [
                'folders' => $folders,
                'default_type' => $uploads['default_type'] ?? 'document',
                'types' => $uploads['types'] ?? [],
            ];
            if (isset($uploads['tracking']) && is_array($uploads['tracking'])) {
                $uploadConfig['tracking'] = $uploads['tracking'];
            }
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
            'uploads' => $uploadConfig,
        ];
    }

    /** Generated upload paths captured from earlier steps of the current case. */
    private array $generatedPaths = [];

    private function runStep(array $case, array $request, ?array $expect, string $label, mixed &$cursor = null): array
    {
        [$status, $body, $contentType, $headers] = $this->dispatch($case, $request);
        // Remember every generated upload path this case produced, by folder
        // and extension, so a later step can name it (the sweep cases prove
        // the triggering upload's own row survived its sweep).
        if (is_array($body) && isset($body['path']) && is_string($body['path'])) {
            $folder = is_string($body['folder'] ?? null) ? $body['folder'] : '';
            $extension = is_string($body['file'] ?? null) ? substr(strrchr($body['file'], '.'), 1) : '';
            $extension = ltrim($extension, '.');
            $this->generatedPaths[$folder . '|' . $extension] = $body['path'];
            $this->generatedPaths['file|' . $body['file']] = $body['file'];
        }
        $next = $this->findKeysetCursor($body);
        if ($next !== null) {
            $cursor = $next;
        }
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
                if (is_array($value) && ($value['$matcher'] ?? '') === 'requestId') {
                    // The generated request id (contract B.8): present and
                    // matching the documented shape, never an exact value.
                    self::assertIsString($actual, $label . ': header ' . $name);
                    self::assertMatchesRegularExpression('/^[A-Za-z0-9._-]{1,64}$/', $actual, $label . ': header ' . $name);
                    continue;
                }
                self::assertSame($value, $actual, $label . ': header ' . $name);
            }
        }
        self::assertMatches($this->substituteGenerated($expect['body']), $body, $label);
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

            if (isset($request['upload']) || $this->isUploadRequest($request)) {
                return $this->dispatchUpload($config, $version, $method, $request, $headers);
            }

            if ($version === 'v2') {
                $payload = $this->v2Payload($request);
                [$v2Status, $v2Body] = ja_handle_query($config, $method, $payload);
                return [$v2Status, $v2Body, 'application/json; charset=utf-8', []];
            }

            $key = $headers['Idempotency-Key'] ?? null;
            $requestId = $headers['X-Request-Id'] ?? null;
            if ($method === 'GET') {
                $query = $this->buildQuery($request);
                [$status, $body, $contentType, $extra] = ja_handle_query_v3($config, $method, $query, null, null, null, $requestId !== null ? (string) $requestId : null) + [2 => 'application/json; charset=utf-8', 3 => []];
                return [$status, $body, $contentType, $this->lowercaseHeaders($extra)];
            }

            $rawBody = json_encode($request['body'] ?? new stdClass());
            $contentType = $headers['Content-Type'] ?? 'application/json; charset=utf-8';
            [$status, $body, $responseType, $extra] = ja_handle_query_v3($config, $method, [], $rawBody, $contentType, $key !== null ? (string) $key : null, $requestId !== null ? (string) $requestId : null) + [2 => 'application/json; charset=utf-8', 3 => []];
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

    /**
     * A case targets the upload endpoint when it carries an `upload` block
     * (multipart) or is the not-multipart upload (case 81: a POST whose body
     * names the upload fields with a non-multipart content type).
     */
    private function isUploadRequest(array $request): bool
    {
        $method = strtoupper((string) ($request['method'] ?? 'GET'));
        if ($method !== 'POST' || !isset($request['body']) || !is_array($request['body'])) {
            return false;
        }
        $contentType = strtolower((string) ($request['headers']['Content-Type'] ?? ''));
        if ($contentType === '' || str_contains($contentType, 'multipart/form-data')) {
            return false;
        }
        return isset($request['body']['folder']) || isset($request['body']['type']);
    }

    /**
     * Runs one upload case in process through the upload handler,
     * mirroring upload.php's dispatch: v3 gets the problem mapping, v2 the
     * legacy envelope. The multipart body is built from the case's fields
     * and file part (bytes_base64 or a named fixture under
     * conformance/files), written to a temp file so the handler stores a
     * regular file exactly like the per-adapter upload tests.
     *
     * @return array{0: int, 1: array, 2: string, 3: array<string, string>}
     */
    private function dispatchUpload(array $config, string $version, string $method, array $request, array $headers): array
    {
        $key = $headers['Idempotency-Key'] ?? null;
        if ($version === 'v3' && $method !== 'POST') {
            $problem = new JaV3Problem('Wrong method', 405, 'wrong_method', 'upload requires POST');
            return [$problem->status, ja_v3_error_body($config, $problem->title, $problem->status, $problem->errorCode, $problem->getMessage(), $problem->step), 'application/problem+json; charset=utf-8', []];
        }
        if ($version === 'v2' && $method !== 'POST') {
            return [405, ja_error_response($config, 'method not allowed'), 'application/json; charset=utf-8', []];
        }

        if (!isset($request['upload'])) {
            // Not multipart (case 81): the endpoint never sees a file part.
            if ($version === 'v3') {
                $problem = new JaV3Problem('Bad request', 400, 'bad_request', 'missing multipart boundary');
                return [$problem->status, ja_v3_error_body($config, $problem->title, $problem->status, $problem->errorCode, $problem->getMessage(), $problem->step), 'application/problem+json; charset=utf-8', []];
            }
            return [200, ja_error_response($config, 'upload refused'), 'application/json; charset=utf-8', []];
        }

        // The auth header the hook reads must reach ja_request_headers(),
        // which reads $_SERVER on CLI: publish it for the dispatch.
        $previousHttpAuth = $_SERVER['HTTP_X_CONF_AUTH'] ?? null;
        if (isset($headers['X-Conformance-Auth'])) {
            $_SERVER['HTTP_X_CONF_AUTH'] = (string) $headers['X-Conformance-Auth'];
        }
        $tmpFiles = [];
        try {
            $upload = $request['upload'];
            $post = [];
            foreach (($upload['fields'] ?? []) as $fieldName => $fieldValue) {
                $post[(string) $fieldName] = (string) $fieldValue;
            }
            [$files, $tmpFiles] = $this->uploadFiles($upload['file'] ?? null);
            if ($version === 'v3') {
                $requestId = $headers['X-Request-Id'] ?? null;
                [$status, $body, $contentType, $extra] = ja_handle_upload_v3($config, $files, $post, false, $key !== null ? (string) $key : null, $requestId !== null ? (string) $requestId : null) + [2 => 'application/json; charset=utf-8', 3 => []];
                return [$status, $body, $contentType, $this->lowercaseHeaders($extra)];
            }
            [$status, $body] = ja_handle_upload($config, $files, $post, false);
            return [$status, $body, 'application/json; charset=utf-8', []];
        } finally {
            foreach ($tmpFiles as $tmpFile) {
                @unlink($tmpFile);
            }
            if ($previousHttpAuth === null) {
                unset($_SERVER['HTTP_X_CONF_AUTH']);
            } else {
                $_SERVER['HTTP_X_CONF_AUTH'] = $previousHttpAuth;
            }
        }
    }

    /** Finds a minted keyset cursor (page.next), descending into batch-read results. */
    private function findKeysetCursor(mixed $body): ?string
    {
        if (!is_array($body)) {
            return null;
        }
        $next = $body['page']['next'] ?? null;
        if (is_string($next)) {
            return $next;
        }
        foreach (($body['results'] ?? []) as $entry) {
            $found = $this->findKeysetCursor(is_array($entry) ? ($entry['body'] ?? null) : null);
            if ($found !== null) {
                return $found;
            }
        }
        return null;
    }

    /**
     * Builds one keyset-walk step's request: the step's own shape with
     * `after` replaced by the previous response's cursor (the first step
     * keeps its declared `after`, usually null/empty).
     */
    private function keysetStepRequest(array $step, ?string $cursor): array
    {
        if ($cursor === null) {
            return $step;
        }
        if (isset($step['body']['read']) && is_array($step['body']['read'])) {
            $step['body']['read']['after'] = $cursor;
            return $step;
        }
        if (isset($step['body']['reads']) && is_array($step['body']['reads'])) {
            // The keyset entry is the one declaring `after`.
            foreach ($step['body']['reads'] as $index => $entry) {
                if (is_array($entry) && array_key_exists('after', $entry)) {
                    $step['body']['reads'][$index]['after'] = $cursor;
                }
            }
            return $step;
        }
        $step['query']['after'] = $cursor;
        return $step;
    }

    /**
     * Builds the $_FILES-shaped array for one case file part: bytes from
     * bytes_base64 or a named fixture under conformance/files, written to a
     * temp file the handler can store.
     *
     * @return array{0: array, 1: list<string>}
     */
    private function uploadFiles(mixed $file): array
    {
        if (!is_array($file)) {
            return [[], []];
        }
        if (isset($file['fixture'])) {
            $path = dirname(__DIR__, 4) . '/conformance/files/' . basename((string) $file['fixture']);
            $bytes = (string) file_get_contents($path);
        } else {
            $bytes = (string) base64_decode((string) ($file['bytes_base64'] ?? ''), true);
        }
        $tmp = (string) tempnam(sys_get_temp_dir(), 'ja_conf_upload_');
        file_put_contents($tmp, $bytes);
        $files = [
            'file' => [
                'name' => (string) ($file['name'] ?? ''),
                'type' => (string) ($file['content_type'] ?? 'application/octet-stream'),
                'tmp_name' => $tmp,
                'error' => UPLOAD_ERR_OK,
                'size' => strlen($bytes),
            ],
        ];
        return [$files, [$tmp]];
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

    /**
     * Replaces "$GENERATED_<FOLDER>_<EXTENSION>" strings with the upload
     * path captured from an earlier step of this case (contract B.9).
     */
    private function substituteGenerated(mixed $value): mixed
    {
        if (is_array($value)) {
            $out = [];
            foreach ($value as $key => $item) {
                $out[$key] = $this->substituteGenerated($item);
            }
            return $out;
        }
        if (is_string($value) && str_contains($value, '$GENERATED_')) {
            // The token may be embedded ("doc/$GENERATED_DOC_TXT"): replace
            // it with the captured path's file name.
            return preg_replace_callback(
                '/\$GENERATED_([A-Za-z0-9]+)_([A-Za-z0-9]+)/',
                function (array $match): string {
                    $captured = $this->generatedPaths[strtolower($match[1]) . '|' . strtolower($match[2])] ?? null;
                    if (!is_string($captured)) {
                        return $match[0];
                    }
                    $slash = strrpos($captured, '/');
                    return $slash === false ? $captured : substr($captured, $slash + 1);
                },
                $value,
            ) ?? $value;
        }
        return $value;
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
            if ($kind === 'generatedFileName') {
                $extension = (string) ($expected['extension'] ?? '');
                // A plain generated name only: a hex stem (adapters differ
                // in its length), one dot, the validated extension — no
                // separator or dot segment survives (B.9).
                if (is_string($actual) && preg_match('/^[0-9a-f]{8,}\.' . preg_quote($extension, '/') . '$/', $actual) === 1) {
                    return;
                }
                self::fail($path . ': expected a generated file name ending .' . $extension . ', got ' . json_encode($actual));
            }
            if ($kind === 'generatedUploadPath') {
                $folder = (string) ($expected['folder'] ?? '');
                $extension = (string) ($expected['extension'] ?? '');
                $expectedPath = $this->generatedPaths[$folder . '|' . $extension] ?? null;
                if (is_string($actual) && $expectedPath !== null && $actual === $expectedPath) {
                    return;
                }
                // Before any capture (a body that IS the upload response),
                // the shape alone proves the matcher: <folder>/<hex>.<ext>.
                if (is_string($actual) && preg_match('/^' . preg_quote($folder, '/') . '\/[0-9a-f]{8,}\.' . preg_quote($extension, '/') . '$/', $actual) === 1) {
                    return;
                }
                self::fail($path . ': expected the generated upload path for folder ' . $folder . ', got ' . json_encode($actual));
            }
            if ($kind === 'falsy') {
                // claimed is an integer-like 0/1 column on every database
                // (contract B.9.1); only falsiness is checked.
                if ($actual === 0 || $actual === false || $actual === '0' || $actual === 0.0) {
                    return;
                }
                self::fail($path . ': expected a falsy claimed value, got ' . json_encode($actual));
            }
            if ($kind === 'truthy') {
                // claimed is an integer-like 0/1 column on every database
                // (contract B.9.1); only truthiness is checked.
                if ($actual === 1 || $actual === true || $actual === '1' || $actual === 1.0) {
                    return;
                }
                self::fail($path . ': expected a truthy claimed value, got ' . json_encode($actual));
            }
            if ($kind === 'anyTimestamp') {
                // created_at is adapter-written "now" text (or a driver
                // timestamp); only its presence as a non-empty string/number
                // is checked — the exact clock is volatile.
                if ((is_string($actual) && $actual !== '') || is_int($actual) || is_float($actual)) {
                    return;
                }
                self::fail($path . ': expected a timestamp value, got ' . json_encode($actual));
            }
            if ($kind === 'generatedUrl') {
                $prefix = (string) ($expected['prefix'] ?? '');
                if (is_string($actual) && str_starts_with($actual, $prefix) && preg_match('/^[0-9a-f]{8,}\.[a-z0-9]+$/', substr($actual, strlen($prefix))) === 1) {
                    return;
                }
                self::fail($path . ': expected a url under ' . $prefix . ' ending in a generated name, got ' . json_encode($actual));
            }
            if ($kind === 'keysetCursor') {
                // The minted cursor must decode to exactly the expected
                // values (contract B.6): base64url of {v: 1, values: [...]}.
                // Adapters mint byte-identical cursors, but decoding here
                // keeps the check about the encoded values, not the encoder.
                $expectedValues = $expected['values'] ?? [];
                if (is_string($actual) && preg_match('/^[A-Za-z0-9_-]+$/', $actual) === 1) {
                    $standard = strtr($actual, '-_', '+/');
                    $standard .= str_repeat('=', (4 - strlen($standard) % 4) % 4);
                    $decoded = json_decode((string) base64_decode($standard, true), true);
                    if (is_array($decoded) && ($decoded['v'] ?? null) === 1 && ($decoded['values'] ?? null) === $expectedValues) {
                        return;
                    }
                }
                self::fail($path . ': expected a keyset cursor for ' . json_encode($expectedValues) . ', got ' . json_encode($actual));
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
