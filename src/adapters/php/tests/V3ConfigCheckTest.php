<?php

declare(strict_types=1);

use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * The v3 configuration check (docs/backend-contract.md, Part B "configuration
 * check"): one failing case per rule, the complete list from a broken
 * config, none from a valid one, and a broken query not stopping a valid
 * one from being served. The command-line script's exit code is covered
 * here too (PHP: the script's exit code).
 */
final class V3ConfigCheckTest extends TestCase
{
    private string $dbFile;

    protected function setUp(): void
    {
        $this->dbFile = (string) tempnam(sys_get_temp_dir(), 'ja_v3_check_db_');
        $pdo = new PDO('sqlite:' . $this->dbFile);
        $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
        $pdo->exec('CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, age INTEGER)');
        $pdo->exec("INSERT INTO users (name, age) VALUES ('alice', 30), ('bob', 40)");
    }

    protected function tearDown(): void
    {
        if (is_file($this->dbFile)) {
            @unlink($this->dbFile);
        }
    }

    private function validConfig(): array
    {
        return [
            'debug' => false,
            'log' => null,
            'auth' => ['hook' => static fn (): bool => true],
            'paging' => ['default_size' => 2, 'max_size' => 3],
            'hosts' => [
                'main' => [
                    'dsn' => 'sqlite:' . $this->dbFile,
                    'idempotency_table' => 'ja_idempotency_keys',
                ],
            ],
            'v3' => [
                'queries' => [
                    'getUser' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name FROM users WHERE id = :id',
                        'params' => ['id'],
                    ],
                    'listUsers' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name FROM users WHERE {filters} ORDER BY id',
                        'params' => [],
                        'filters' => ['id', 'name', 'age'],
                    ],
                    'castUser' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name FROM users WHERE age > :age AND CAST(age AS TEXT) = CAST(:ageText AS TEXT)',
                        'params' => ['age', 'ageText'],
                    ],
                    'insertUser' => [
                        'kind' => 'write',
                        'connection' => 'main',
                        'sql' => 'INSERT INTO users (name, age) VALUES (:name, :age)',
                        'params' => ['name', 'age'],
                    ],
                ],
            ],
        ];
    }

    private function problemsFor(array $mutated): array
    {
        return ja_v3_check_config($mutated);
    }

    public function testValidConfigReturnsNoProblems(): void
    {
        self::assertSame([], $this->problemsFor($this->validConfig()));
    }

    /** @return array<string, array{0: callable(array): array, 1: string}> */
    public static function brokenConfigProvider(): array
    {
        return [
            'kind is neither read nor write' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['kind'] = 'delete';
                    return $config;
                },
                'getUser: kind must be read or write.',
            ],
            'sql is missing' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['sql'] = '';
                    return $config;
                },
                'getUser: sql is missing or empty.',
            ],
            'connection does not exist' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['connection'] = 'missing';
                    return $config;
                },
                'getUser: the connection it names does not exist.',
            ],
            'timeout zero' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['timeout'] = 0;
                    return $config;
                },
                'getUser: timeout must be a positive integer in whole seconds.',
            ],
            'timeout fractional' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['timeout'] = 1.5;
                    return $config;
                },
                'getUser: timeout must be a positive integer in whole seconds.',
            ],
            'timeout negative' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['timeout'] = -5;
                    return $config;
                },
                'getUser: timeout must be a positive integer in whole seconds.',
            ],
            'timeout not enforced on sqlite' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['timeout'] = 10;
                    return $config;
                },
                'getUser: timeout is not enforced on the sqlite PDO driver (only pgsql, mysql SELECTs and sqlsrv enforce a limit).',
            ],
            'default timeout invalid' => [
                static function (array $config): array {
                    $config['v3']['query_timeout'] = 'soon';
                    return $config;
                },
                'the configured default query timeout (v3.query_timeout) must be a positive integer in whole seconds.',
            ],
            'undeclared placeholder' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['sql'] = 'SELECT id FROM users WHERE id = :id AND age = :age';
                    return $config;
                },
                'getUser: placeholder :age is not declared.',
            ],
            'declared parameter unused' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['params'] = ['id', 'age'];
                    return $config;
                },
                'getUser: declared parameter age is not used in the sql.',
            ],
            'keyset on a write query' => [
                static function (array $config): array {
                    $config['v3']['queries']['insertUser']['keyset'] = [['column' => 'id', 'order' => 'asc']];
                    return $config;
                },
                'insertUser: a write query must not declare a keyset.',
            ],
            'keyset with too many columns' => [
                static function (array $config): array {
                    $config['v3']['queries']['listUsers']['keyset'] = [
                        ['column' => 'id', 'order' => 'asc'],
                        ['column' => 'name', 'order' => 'asc'],
                        ['column' => 'age', 'order' => 'asc'],
                        ['column' => 'id', 'order' => 'asc'],
                    ];
                    return $config;
                },
                'listUsers: the keyset must declare 1 to 3 columns.',
            ],
            'keyset column is not an identifier' => [
                static function (array $config): array {
                    $config['v3']['queries']['listUsers']['keyset'] = [['column' => 'id; DROP TABLE users', 'order' => 'asc']];
                    return $config;
                },
                'listUsers: a keyset column is not a valid identifier.',
            ],
            'keyset column repeated' => [
                static function (array $config): array {
                    $config['v3']['queries']['listUsers']['keyset'] = [
                        ['column' => 'age', 'order' => 'asc'],
                        ['column' => 'age', 'order' => 'desc'],
                    ];
                    return $config;
                },
                'listUsers: keyset column age is repeated.',
            ],
            'keyset order is invalid' => [
                static function (array $config): array {
                    $config['v3']['queries']['listUsers']['keyset'] = [['column' => 'age', 'order' => 'up']];
                    return $config;
                },
                'listUsers: keyset column age must declare order asc or desc.',
            ],
            'server parameter also a client parameter' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['server_params'] = ['id'];
                    return $config;
                },
                'getUser: server parameter id is also declared as a client parameter.',
            ],
            'array parameter outside params' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['array_params'] = ['age'];
                    return $config;
                },
                'getUser: array parameter age is not a declared client parameter.',
            ],
            'array parameter also a server parameter' => [
                static function (array $config): array {
                    // The name sits in all three lists: the server-overlap
                    // problem is reported alongside the array-in-server one.
                    $config['v3']['queries']['getUser']['array_params'] = ['id'];
                    $config['v3']['queries']['getUser']['server_params'] = ['id'];
                    return $config;
                },
                'getUser: array parameter id is also declared as a server parameter.',
            ],
            'write with a filters marker' => [
                static function (array $config): array {
                    $config['v3']['queries']['insertUser']['sql'] = 'INSERT INTO users (name, age) VALUES (:name, :age) WHERE {filters}';
                    return $config;
                },
                'insertUser: a write query must not contain a {filters} marker.',
            ],
            'read lists filter columns without a marker' => [
                static function (array $config): array {
                    $config['v3']['queries']['listUsers']['sql'] = 'SELECT id, name FROM users ORDER BY id';
                    return $config;
                },
                'listUsers: a read that lists filter columns must contain exactly one {filters} marker.',
            ],
            'read with two markers and filter columns' => [
                static function (array $config): array {
                    $config['v3']['queries']['listUsers']['sql'] = 'SELECT id, name FROM users WHERE {filters} AND {filters}';
                    return $config;
                },
                'listUsers: a read that lists filter columns must contain exactly one {filters} marker.',
            ],
            'read with a marker but no filter columns' => [
                static function (array $config): array {
                    $config['v3']['queries']['listUsers']['filters'] = [];
                    return $config;
                },
                'listUsers: a read with a {filters} marker must list at least one filter column.',
            ],
            'invalid filter column' => [
                static function (array $config): array {
                    $config['v3']['queries']['listUsers']['filters'] = ['id', 'name; DROP TABLE users'];
                    return $config;
                },
                'listUsers: filter column name; DROP TABLE users is not a valid identifier.',
            ],
            'reserved ja_f name' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['sql'] = 'SELECT id FROM users WHERE id = :ja_f0';
                    $config['v3']['queries']['getUser']['params'] = ['ja_f0'];
                    return $config;
                },
                'getUser: parameter ja_f0 collides with a name the engine generates.',
            ],
            'reserved ja_limit name' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['sql'] = 'SELECT id FROM users WHERE id = :ja_limit';
                    $config['v3']['queries']['getUser']['params'] = ['ja_limit'];
                    return $config;
                },
                'getUser: parameter ja_limit collides with a name the engine generates.',
            ],
            'reserved ja_offset name' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['sql'] = 'SELECT id FROM users WHERE id = :ja_offset';
                    $config['v3']['queries']['getUser']['params'] = ['ja_offset'];
                    return $config;
                },
                'getUser: parameter ja_offset collides with a name the engine generates.',
            ],
            'reserved ja_a name' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['sql'] = 'SELECT id FROM users WHERE id = :ja_a1_0';
                    $config['v3']['queries']['getUser']['params'] = ['ja_a1_0'];
                    return $config;
                },
                'getUser: parameter ja_a1_0 collides with a name the engine generates.',
            ],
            'reserved ja_k name' => [
                static function (array $config): array {
                    $config['v3']['queries']['getUser']['sql'] = 'SELECT id FROM users WHERE id = :ja_k0_1';
                    $config['v3']['queries']['getUser']['params'] = ['ja_k0_1'];
                    return $config;
                },
                'getUser: parameter ja_k0_1 collides with a name the engine generates.',
            ],
            'invalid idempotency table' => [
                static function (array $config): array {
                    $config['hosts']['main']['idempotency_table'] = 'keys; DROP TABLE users';
                    return $config;
                },
                'connection main: the configured idempotency table name is not a valid identifier.',
            ],
            'invalid paging dialect' => [
                static function (array $config): array {
                    $config['paging']['dialect'] = 'nonsense';
                    return $config;
                },
                'the configured paging dialect "nonsense" is not valid; use "limit" or "offset_fetch".',
            ],
        ];
    }

    #[DataProvider('brokenConfigProvider')]
    public function testOneProblemPerRule(callable $mutate, string $expected): void
    {
        $problems = $this->problemsFor($mutate($this->validConfig()));
        self::assertContains($expected, $problems, implode("\n", $problems));
    }

    public function testDoubleColonCastIsNotAPlaceholder(): void
    {
        $config = $this->validConfig();
        $config['v3']['queries']['getUser']['sql'] = "SELECT id, (age::text) AS age_text FROM users WHERE id = :id";
        self::assertSame([], $this->problemsFor($config));
    }

    public function testSeveralProblemsReturnAllOfThem(): void
    {
        $config = $this->validConfig();
        $config['v3']['queries']['getUser']['connection'] = 'missing';
        $config['v3']['queries']['getUser']['sql'] = 'SELECT id FROM users WHERE id = :id AND age = :age';
        $config['v3']['queries']['insertUser']['sql'] = 'INSERT INTO users (name, age) VALUES (:name, :age) WHERE {filters}';
        $config['hosts']['main']['idempotency_table'] = 'bad table';

        $problems = $this->problemsFor($config);
        self::assertContains('getUser: the connection it names does not exist.', $problems);
        self::assertContains('getUser: placeholder :age is not declared.', $problems);
        self::assertContains('insertUser: a write query must not contain a {filters} marker.', $problems);
        self::assertContains('connection main: the configured idempotency table name is not a valid identifier.', $problems);
        self::assertCount(4, $problems);
    }

    public function testBrokenQueryDoesNotStopAValidOneFromBeingServed(): void
    {
        $config = $this->validConfig();
        $config['v3']['queries']['broken'] = [
            'kind' => 'read',
            'connection' => 'main',
            'sql' => 'SELECT id FROM users WHERE id = :id AND age = :undeclared',
            'params' => ['id'],
        ];

        // The valid neighbour still serves...
        [$status, $body] = ja_handle_query_v3($config, 'GET', ['name' => 'getUser', 'params' => '{"id":1}']);
        self::assertSame(200, $status);
        self::assertSame('alice', $body['data'][0]['name']);

        // ...and the broken query still answers its existing 500.
        [$status, $body] = ja_handle_query_v3($config, 'GET', ['name' => 'broken', 'params' => '{"id":1}']);
        self::assertSame(500, $status);
        self::assertSame('server_error', $body['code']);

        self::assertContains('broken: placeholder :undeclared is not declared.', $this->problemsFor($config));
    }

    public function testCheckScriptExitsZeroForAValidConfig(): void
    {
        $path = $this->writeConfigFile($this->validConfig());
        [$output, $exitCode] = $this->runCheckScript($path);
        self::assertSame(0, $exitCode, $output);
        self::assertStringContainsString('valid', $output);
    }

    public function testCheckScriptExitsNonZeroAndPrintsProblems(): void
    {
        $config = $this->validConfig();
        $config['v3']['queries']['getUser']['connection'] = 'missing';
        $config['v3']['queries']['insertUser']['sql'] = 'INSERT INTO users (name, age) VALUES (:name, :age) WHERE {filters}';
        $path = $this->writeConfigFile($config);

        [$output, $exitCode] = $this->runCheckScript($path);
        self::assertSame(1, $exitCode, $output);
        self::assertStringContainsString('getUser: the connection it names does not exist.', $output);
        self::assertStringContainsString('insertUser: a write query must not contain a {filters} marker.', $output);
    }

    public function testCheckScriptExitsNonZeroForAMissingFile(): void
    {
        [, $exitCode] = $this->runCheckScript(sys_get_temp_dir() . '/ja_no_such_config_' . bin2hex(random_bytes(4)) . '.php');
        self::assertSame(1, $exitCode);
    }

    public function testManifestQueryServesAndValidatesLikeAnInlineOne(): void
    {
        // Contract B.3.2: a manifest-only query loads through v3.manifest,
        // serves, and is checked with the same rules (here: a broken
        // manifest query is reported and answers 500, its valid neighbour
        // in the same file still serves).
        $manifestPath = (string) tempnam(sys_get_temp_dir(), 'ja_manifest_') . '.json';
        file_put_contents($manifestPath, (string) json_encode([
            'queries' => [
                'manifestUser' => [
                    'kind' => 'read',
                    'connection' => 'main',
                    'sql' => 'SELECT id, name FROM users WHERE id = :id',
                    'params' => ['id'],
                    'param_types' => ['id' => 'number'],
                    'row' => ['id' => 'number', 'name' => 'string'],
                ],
                'manifestBroken' => [
                    'kind' => 'read',
                    'connection' => 'main',
                    'sql' => 'SELECT id FROM users WHERE id = :id AND age = :undeclared',
                    'params' => ['id'],
                ],
            ],
        ]));
        $config = $this->validConfig();
        $config['v3']['manifest'] = $manifestPath;

        [$status, $body] = ja_handle_query_v3($config, 'GET', ['name' => 'manifestUser', 'params' => '{"id":1}']);
        self::assertSame(200, $status);
        self::assertSame('alice', $body['data'][0]['name']);

        [$status, $body] = ja_handle_query_v3($config, 'GET', ['name' => 'manifestBroken', 'params' => '{"id":1}']);
        self::assertSame(500, $status);
        self::assertSame('server_error', $body['code']);

        $problems = $this->problemsFor($config);
        self::assertContains('manifestBroken: placeholder :undeclared is not declared.', $problems);
        @unlink($manifestPath);
    }

    public function testDuplicateInlineAndManifestQueryAnswers500AndIsReported(): void
    {
        $manifestPath = (string) tempnam(sys_get_temp_dir(), 'ja_manifest_') . '.json';
        file_put_contents($manifestPath, (string) json_encode([
            'queries' => [
                'getUser' => [
                    'kind' => 'read',
                    'connection' => 'main',
                    'sql' => 'SELECT id, name FROM users WHERE id = :id',
                    'params' => ['id'],
                ],
            ],
        ]));
        $config = $this->validConfig();
        $config['v3']['manifest'] = $manifestPath;

        [$status, $body] = ja_handle_query_v3($config, 'GET', ['name' => 'getUser', 'params' => '{"id":1}']);
        self::assertSame(500, $status);
        self::assertSame('server_error', $body['code']);

        $problems = $this->problemsFor($config);
        self::assertContains('getUser: the query is declared both inline and in the query manifest.', $problems);
        @unlink($manifestPath);
    }

    public function testMissingManifestIsReportedAndInlineQueriesStillServe(): void
    {
        $config = $this->validConfig();
        $config['v3']['manifest'] = sys_get_temp_dir() . '/ja_no_such_manifest_' . bin2hex(random_bytes(4)) . '.json';

        $problems = $this->problemsFor($config);
        self::assertNotEmpty($problems);
        self::assertStringContainsString('could not be read', implode("\n", $problems));

        [$status, $body] = ja_handle_query_v3($config, 'GET', ['name' => 'getUser', 'params' => '{"id":1}']);
        self::assertSame(200, $status);
        self::assertSame('alice', $body['data'][0]['name']);

        [$status, $body] = ja_handle_query_v3($config, 'GET', ['name' => 'manifestOnly', 'params' => '{}']);
        self::assertSame(404, $status);
        self::assertSame('unknown_query', $body['code']);
    }

    public function testUnparsableManifestIsReportedAndInlineQueriesStillServe(): void
    {
        $manifestPath = (string) tempnam(sys_get_temp_dir(), 'ja_manifest_') . '.json';
        file_put_contents($manifestPath, 'not json {');
        $config = $this->validConfig();
        $config['v3']['manifest'] = $manifestPath;

        $problems = $this->problemsFor($config);
        self::assertStringContainsString('is not valid JSON', implode("\n", $problems));

        [$status] = ja_handle_query_v3($config, 'GET', ['name' => 'getUser', 'params' => '{"id":1}']);
        self::assertSame(200, $status);
        @unlink($manifestPath);
    }

    private function writeConfigFile(array $config): string
    {
        $path = (string) tempnam(sys_get_temp_dir(), 'ja_check_cfg_') . '.php';
        // var_export cannot render the auth hook closure; the check never
        // calls it, so the exported file carries no hook.
        $config['auth'] = ['hook' => null];
        file_put_contents($path, '<?php return ' . var_export($config, true) . ';');
        return $path;
    }

    /**
     * @return array{0: string, 1: int}
     */
    private function runCheckScript(string $configPath): array
    {
        $script = __DIR__ . '/../bin/check-config.php';
        $command = escapeshellarg(PHP_BINARY) . ' ' . escapeshellarg($script) . ' ' . escapeshellarg($configPath) . ' 2>&1';
        $output = [];
        $exitCode = 0;
        exec($command, $output, $exitCode);
        return [implode("\n", $output), $exitCode];
    }
}
