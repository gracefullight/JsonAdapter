<?php

declare(strict_types=1);

use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * Covers protocol v3 (docs/backend-contract.md Part B) against SQLite:
 * version selection, named queries and parameters, filters, strict paging,
 * method/kind checks, the three-value auth hook, problem details and uploads.
 * v2 behaviour stays covered by AdapterTest.
 */
final class V3Test extends TestCase
{
    private string $dbFile;

    private string $otherDbFile;

    private string $uploadDir;

    /** @var list<string> */
    private array $tempFiles = [];

    protected function setUp(): void
    {
        $this->dbFile = (string) tempnam(sys_get_temp_dir(), 'ja_v3_db_');
        $this->otherDbFile = (string) tempnam(sys_get_temp_dir(), 'ja_v3_other_db_');
        $pdo = new PDO('sqlite:' . $this->dbFile);
        $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
        $pdo->exec('CREATE TABLE users (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            age INTEGER,
            status TEXT,
            created_at TEXT
        )');
        $insert = $pdo->prepare('INSERT INTO users (name, age, status, created_at) VALUES (?, ?, ?, ?)');
        $insert->execute(['alice', 30, 'active', '2026-01-01']);
        $insert->execute(['bob', 40, 'active', '2026-02-01']);
        $insert->execute(['carol', 20, 'inactive', '2026-03-01']);
        $insert->execute(['dave', 50, 'active', '2026-04-01']);

        $this->uploadDir = sys_get_temp_dir() . DIRECTORY_SEPARATOR . 'ja_v3_up_' . bin2hex(random_bytes(4));
        mkdir($this->uploadDir, 0777, true);

        // The idempotency table a site creates and names in the connection
        // config (contract B.2.4); the adapter itself never creates it.
        $pdo->exec('CREATE TABLE ja_idempotency_keys (
            idempotency_key TEXT PRIMARY KEY,
            fingerprint TEXT NOT NULL,
            response_body TEXT NULL,
            created_at TEXT NOT NULL
        )');
    }

    protected function tearDown(): void
    {
        if (is_file($this->dbFile)) {
            @unlink($this->dbFile);
        }
        if (is_file($this->otherDbFile)) {
            @unlink($this->otherDbFile);
        }
        foreach ($this->tempFiles as $file) {
            if (is_file($file)) {
                @unlink($file);
            }
        }
        foreach (glob($this->uploadDir . '/*') ?: [] as $stored) {
            @unlink($stored);
        }
        @rmdir($this->uploadDir);
    }

    private function config(array $overrides = []): array
    {
        $config = [
            'debug' => false,
            'log' => null,
            'auth' => ['hook' => null],
            'paging' => ['default_size' => 2, 'max_size' => 3],
            'hosts' => [
                'main' => [
                    'dsn' => 'sqlite:' . $this->dbFile,
                    'idempotency_table' => 'ja_idempotency_keys',
                ],
                // A second connection onto its own (empty) database file, so the
                // mixed-connection refusal test can prove neither side ran.
                'other' => [
                    'dsn' => 'sqlite:' . $this->otherDbFile,
                ],
            ],
            'v3' => [
                'queries' => [
                    'getUser' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name, age, status FROM users WHERE id = :id',
                        'params' => ['id'],
                    ],
                    'listUsers' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name, age, status FROM users WHERE {filters} ORDER BY id',
                        'params' => [],
                        'filters' => ['id', 'name', 'age', 'status', 'created_at'],
                    ],
                    'listUsersKeyset' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name, age, status FROM users WHERE {filters}',
                        'params' => [],
                        'filters' => ['id', 'name', 'age', 'status'],
                        'keyset' => [
                            ['column' => 'age', 'order' => 'desc'],
                            ['column' => 'id', 'order' => 'desc'],
                        ],
                    ],
                    'countByStatus' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name FROM users WHERE status = :status AND {filters} ORDER BY id',
                        'params' => ['status'],
                        'filters' => ['age'],
                    ],
                    'getUsersByIds' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name, age, status FROM users WHERE id IN (:ids) ORDER BY id',
                        'params' => ['ids'],
                        'array_params' => ['ids'],
                    ],
                    'getUsersByIdsTwice' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name, age, status FROM users WHERE id IN (:ids) OR id IN (:ids) ORDER BY id',
                        'params' => ['ids'],
                        'array_params' => ['ids'],
                    ],
                    'insertUser' => [
                        'kind' => 'write',
                        'connection' => 'main',
                        'sql' => 'INSERT INTO users (name, age, status) VALUES (:name, :age, :status)',
                        'params' => ['name', 'age', 'status'],
                    ],
                    'deactivateUsers' => [
                        'kind' => 'write',
                        'connection' => 'main',
                        'sql' => "UPDATE users SET status = 'inactive' WHERE id IN (:ids)",
                        'params' => ['ids'],
                        'array_params' => ['ids'],
                    ],
                    'renameUser' => [
                        'kind' => 'write',
                        'connection' => 'main',
                        'sql' => 'UPDATE users SET name = :name WHERE id = :id',
                        'params' => ['name', 'id'],
                    ],
                    'getOwnUser' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name, age, status FROM users WHERE id = :userId',
                        'params' => [],
                        'server_params' => ['userId'],
                    ],
                    'renameOwnUser' => [
                        'kind' => 'write',
                        'connection' => 'main',
                        'sql' => 'UPDATE users SET name = :name WHERE id = :userId',
                        'params' => ['name'],
                        'server_params' => ['userId'],
                    ],
                    'insertUserOther' => [
                        'kind' => 'write',
                        'connection' => 'other',
                        'sql' => 'INSERT INTO users (name, age, status) VALUES (:name, :age, :status)',
                        'params' => ['name', 'age', 'status'],
                    ],
                    'nullableKeyset' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name, age, status FROM users WHERE {filters}',
                        'params' => [],
                        'filters' => ['status'],
                        'keyset' => [
                            ['column' => 'age', 'order' => 'asc'],
                            ['column' => 'id', 'order' => 'asc'],
                        ],
                    ],
                ],
            ],
            'uploads' => [
                'folders' => [
                    'doc' => ['dir' => $this->uploadDir, 'url' => '/storage/doc'],
                ],
                'default_type' => 'document',
                'types' => [
                    'document' => [
                        'extensions' => ['txt'],
                        'mime_types' => ['text/plain'],
                        'max_size' => 100,
                    ],
                ],
            ],
        ];

        return array_replace_recursive($config, $overrides);
    }

    /**
     * @return array{0: int, 1: array}
     */
    private function read(array $config, array $query): array
    {
        return ja_handle_query_v3($config, 'GET', $query);
    }

    /**
     * @return array{0: int, 1: array}
     */
    private function write(array $config, string $body, string $contentType = 'application/json; charset=utf-8'): array
    {
        return ja_handle_query_v3($config, 'POST', [], $body, $contentType);
    }

    /**
     * @return array{0: int, 1: array, 2?: string, 3?: array<string, string>}
     */
    private function keyedWrite(array $config, string $body, ?string $key): array
    {
        return ja_handle_query_v3($config, 'POST', [], $body, 'application/json; charset=utf-8', $key);
    }

    private function userCount(): int
    {
        [, $body] = $this->read($this->config(), ['name' => 'listUsers']);
        return is_array($body['data'] ?? null) ? count($body['data']) : -1;
    }

    private function keyCount(): int
    {
        $pdo = new PDO('sqlite:' . $this->dbFile);
        $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
        return (int) $pdo->query('SELECT COUNT(*) FROM ja_idempotency_keys')->fetchColumn();
    }

    // -- version selection -------------------------------------------------

    public function testMissingVersionHeaderSelectsV3(): void
    {
        self::assertSame('v3', ja_protocol_version([]));
    }

    public function testVersionTwoSelectsV2(): void
    {
        self::assertSame('v2', ja_protocol_version(['X-JA-Version' => '2']));
    }

    public function testVersionThreeSelectsV3(): void
    {
        self::assertSame('v3', ja_protocol_version(['X-JA-Version' => '3']));
    }

    #[DataProvider('badVersionProvider')]
    public function testAnyOtherVersionValueIsABadRequest(string $value): void
    {
        try {
            ja_protocol_version(['X-JA-Version' => $value]);
            self::fail('expected a JaV3Problem');
        } catch (JaV3Problem $e) {
            self::assertSame(400, $e->status);
            self::assertSame('bad_request', $e->errorCode);
        }
    }

    /** @return array<string, array{0: string}> */
    public static function badVersionProvider(): array
    {
        return ['4' => ['4'], '3.0' => ['3.0'], 'four' => ['four'], 'empty' => ['']];
    }

    public function testProblemBodyHasTheContractFields(): void
    {
        $body = ja_v3_error_body(null, 'Unknown query', 404, 'unknown_query');
        self::assertSame(['type' => 'about:blank', 'title' => 'Unknown query', 'status' => 404, 'code' => 'unknown_query'], $body);
    }

    public function testDetailIsOnlyPresentWithDebug(): void
    {
        self::assertArrayNotHasKey('detail', ja_v3_error_body(null, 'Bad request', 400, 'bad_request', 'why'));
        self::assertSame('why', ja_v3_error_body(['debug' => true], 'Bad request', 400, 'bad_request', 'why')['detail']);
        self::assertArrayNotHasKey('detail', ja_v3_error_body(['debug' => true], 'Bad request', 400, 'bad_request'));
    }

    // -- reads -------------------------------------------------------------

    public function testReadBindsNamedParameters(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUser', 'params' => '{"id":2}']);
        self::assertSame(200, $status);
        self::assertSame([['id' => 2, 'name' => 'bob', 'age' => 40, 'status' => 'active']], $body['data']);
    }

    public function testReadWithoutParamsRunsWhenNoneAreDeclared(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsers']);
        self::assertSame(200, $status);
        self::assertCount(4, $body['data']);
    }

    public function testUnknownQueryIs404(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'missing']);
        self::assertSame(404, $status);
        self::assertSame('unknown_query', $body['code']);
    }

    public function testMissingNameIs400(): void
    {
        [$status, $body] = $this->read($this->config(), []);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testMissingDeclaredParameterIs400(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUser', 'params' => '{}']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testUnknownParameterIs400(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUser', 'params' => '{"id":1,"extra":2}']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testMalformedParamsJsonIs400(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUser', 'params' => '{nope']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testArrayParameterValueIs400(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUser', 'params' => '{"id":[1,2]}']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    // -- array parameters (contract B.4) -----------------------------------

    public function testArrayParameterWithOneValueRuns(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUsersByIds', 'params' => '{"ids":[2]}']);
        self::assertSame(200, $status);
        self::assertSame(['bob'], array_column($body['data'], 'name'));
    }

    public function testArrayParameterWithManyValuesRuns(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUsersByIds', 'params' => '{"ids":[1,3]}']);
        self::assertSame(200, $status);
        self::assertSame(['alice', 'carol'], array_column($body['data'], 'name'));
    }

    public function testArrayParameterNameUsedTwiceRuns(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUsersByIdsTwice', 'params' => '{"ids":[1,3]}']);
        self::assertSame(200, $status);
        self::assertSame(['alice', 'carol'], array_column($body['data'], 'name'));
    }

    public function testEmptyArrayParameterIs400(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUsersByIds', 'params' => '{"ids":[]}']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testOversizedArrayParameterIs400(): void
    {
        // The bound is the existing filters.max_in_values (default 100).
        $values = implode(',', range(1, 101));
        [$status, $body] = $this->read($this->config(), ['name' => 'getUsersByIds', 'params' => '{"ids":[' . $values . ']}']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testNonScalarArrayElementIs400(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUsersByIds', 'params' => '{"ids":[[1]]}']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testScalarForAnArrayParameterIs400(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUsersByIds', 'params' => '{"ids":1}']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testArrayParameterValuesStayBound(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUsersByIds', 'params' => '{"ids":["1) OR (1=1"]}']);
        self::assertSame(200, $status);
        self::assertSame([], $body['data']);
    }

    public function testWriteWithAnArrayParameterRuns(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"name":"deactivateUsers","params":{"ids":[1,2]}}');
        self::assertSame(200, $status);
        self::assertSame(2, $body['affected']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":1}']);
        self::assertSame('inactive', $read['data'][0]['status']);
    }

    public function testParameterInjectionStaysBound(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getUser', 'params' => '{"id":"1 OR 1=1"}']);
        self::assertSame(200, $status);
        self::assertSame([], $body['data']);
    }

    public function testReadQueryCalledWithPostIs405(): void
    {
        [$status, $body] = $this->write($this->config(), '{"name":"getUser","params":{"id":1}}');
        self::assertSame(405, $status);
        self::assertSame('wrong_method', $body['code']);
    }

    public function testPutOnTheQueryEndpointIs405(): void
    {
        [$status, $body, $contentType] = ja_handle_query_v3($this->config(), 'PUT', []);
        self::assertSame(405, $status);
        self::assertSame('wrong_method', $body['code']);
        self::assertSame('application/problem+json; charset=utf-8', $contentType);
    }

    // -- paging ------------------------------------------------------------

    public function testPagedReadReportsAppliedValues(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsers', 'page' => '2', 'size' => '2']);
        self::assertSame(200, $status);
        self::assertSame(['page' => 2, 'size' => 2, 'total' => 4], $body['page']);
        self::assertSame([3, 4], array_column($body['data'], 'id'));
    }

    public function testSizeAboveTheMaximumIsClamped(): void
    {
        [, $body] = $this->read($this->config(), ['name' => 'listUsers', 'page' => '1', 'size' => '100']);
        self::assertSame(3, $body['page']['size']);
    }

    public function testMissingSizeUsesTheDefault(): void
    {
        [, $body] = $this->read($this->config(), ['name' => 'listUsers', 'page' => '1']);
        self::assertSame(2, $body['page']['size']);
    }

    public function testSizeWithoutPageIsIgnored(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsers', 'size' => '1']);
        self::assertSame(200, $status);
        self::assertArrayNotHasKey('page', $body);
        self::assertCount(4, $body['data']);
    }

    public function testTotalFalseOnAFullPageReportsHasMoreAndRunsNoCount(): void
    {
        // Four rows at size 2: page 1 is full and a third row exists, so the
        // size + 1 fetch sees more — hasMore true, at most size rows back,
        // and no total field anywhere.
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsers', 'page' => '1', 'size' => '2', 'total' => 'false']);
        self::assertSame(200, $status);
        self::assertSame([1, 2], array_column($body['data'], 'id'));
        self::assertSame(['page' => 1, 'size' => 2, 'hasMore' => true], $body['page']);

        // The statement counter proves the COUNT never ran.
        $this->assertNoCountStatementRan('false');
    }

    public function testTotalFalseOnTheLastPageReportsNoMore(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsers', 'page' => '2', 'size' => '2', 'total' => 'false']);
        self::assertSame(200, $status);
        self::assertSame([3, 4], array_column($body['data'], 'id'));
        self::assertSame(['page' => 2, 'size' => 2, 'hasMore' => false], $body['page']);
    }

    public function testTotalFalseBeyondTheLastPageReportsNoMore(): void
    {
        [, $body] = $this->read($this->config(), ['name' => 'listUsers', 'page' => '9', 'size' => '2', 'total' => 'false']);
        self::assertSame([], $body['data']);
        self::assertSame(false, $body['page']['hasMore']);
    }

    public function testKeysetWalkReturnsEveryRowOnceInOrder(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsersKeyset', 'after' => '', 'size' => '2']);
        self::assertSame(200, $status);
        self::assertSame(['dave', 'bob'], array_column($body['data'], 'name'));
        self::assertSame(2, $body['page']['size']);
        self::assertTrue($body['page']['hasMore']);
        $cursor = $body['page']['next'];
        self::assertIsString($cursor);
        self::assertMatchesRegularExpression('/^[A-Za-z0-9_-]+$/', $cursor);
        $standard = strtr($cursor, '-_', '+/');
        $standard .= str_repeat('=', (4 - strlen($standard) % 4) % 4);
        $decoded = json_decode((string) base64_decode($standard, true), true);
        self::assertSame(['v' => 1, 'values' => [40, 2]], $decoded);

        [$status2, $body2] = $this->read($this->config(), ['name' => 'listUsersKeyset', 'after' => $cursor, 'size' => '2']);
        self::assertSame(200, $status2);
        self::assertSame(['alice', 'carol'], array_column($body2['data'], 'name'));
        self::assertFalse($body2['page']['hasMore']);
        self::assertNull($body2['page']['next']);
    }

    public function testKeysetWithPageIsBadRequest(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsersKeyset', 'after' => '', 'page' => '1']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testKeysetWithTotalIsBadRequest(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsersKeyset', 'after' => '', 'total' => 'false']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testKeysetOnQueryWithoutKeysetIsBadRequest(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsers', 'after' => '']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testMalformedCursorIsBadRequest(): void
    {
        foreach (['not a cursor!!', 'eyJ2IjoxLCJ2YWx1ZXMiOls0MF19', 'eyJ2IjoxLCJ2YWx1ZXMiOls0MCx7fV19', 'eyJ2IjoyLCJ2YWx1ZXMiOls0MCwyXX0', 'eyJ2IjoxLCJ2YWx1ZXMiOls0MCxudWxsXX0'] as $cursor) {
            [$status, $body] = $this->read($this->config(), ['name' => 'listUsersKeyset', 'after' => $cursor]);
            self::assertSame(400, $status, $cursor);
            self::assertSame('bad_request', $body['code']);
        }
    }

    public function testKeysetRunsNoCountQuery(): void
    {
        // The recording statement proves a keyset read never runs the COUNT
        // half of page paging (contract B.6): exactly one statement, no COUNT.
        JaV3TestRecordingStatement::reset();
        $config = $this->config();
        $config['hosts']['main']['options'] = [
            PDO::ATTR_STATEMENT_CLASS => [JaV3TestRecordingStatement::class],
        ];
        [$status, $body] = $this->read($config, ['name' => 'listUsersKeyset', 'after' => '', 'size' => '2']);
        self::assertSame(200, $status);
        self::assertTrue($body['page']['hasMore']);

        $executed = JaV3TestRecordingStatement::$executedSql;
        self::assertCount(1, $executed);
        self::assertStringNotContainsString('COUNT(*)', $executed[0], 'a keyset read must run no COUNT');
    }

    public function testKeysetNullColumnInRowIsServerError(): void
    {
        $pdo = new PDO('sqlite:' . $this->dbFile);
        $pdo->exec("INSERT INTO users (name, age, status) VALUES ('eve', NULL, 'active')");

        // Ascending keyset (nullableKeyset): eve's NULL age sorts first;
        // minting a cursor past her must refuse as a configuration error,
        // never a guessed page position (contract B.6).
        [$status, $body] = $this->read($this->config(), [
            'name' => 'nullableKeyset',
            'filter' => json_encode([['column' => 'status', 'op' => 'eq', 'value' => 'active']]),
            'after' => '',
            'size' => '1',
        ]);
        self::assertSame(500, $status);
        self::assertSame('server_error', $body['code']);
    }

    public function testTotalTrueIsTheDefaultResponseUnchanged(): void
    {
        // Absent and explicit "true" are byte-for-byte the pre-existing
        // envelope (page/size/total, no hasMore).
        foreach ([[], ['total' => 'true']] as $extra) {
            [$status, $body] = $this->read($this->config(), ['name' => 'listUsers', 'page' => '2', 'size' => '2'] + $extra);
            self::assertSame(200, $status);
            self::assertSame(['page' => 2, 'size' => 2, 'total' => 4], $body['page']);
            self::assertSame([3, 4], array_column($body['data'], 'id'));
        }
    }

    #[DataProvider('pagingIsolationDriverProvider')]
    public function testPagingIsolationStatementPerDriver(string $driver, ?string $expected): void
    {
        // The pure per-driver decision (contract B.6): only PostgreSQL needs
        // an isolation statement (its default READ COMMITTED does not
        // snapshot COUNT + page together). MySQL/MariaDB already defaults to
        // REPEATABLE READ, SQLite transactions are snapshots, and every
        // other driver keeps its default level — never raised.
        self::assertSame($expected, ja_v3_paging_isolation_statement($driver));
    }

    /** @return array<string, array{0: string, 1: ?string}> */
    public static function pagingIsolationDriverProvider(): array
    {
        return [
            'pgsql' => ['pgsql', 'SET TRANSACTION ISOLATION LEVEL REPEATABLE READ'],
            'mysql' => ['mysql', null],
            'sqlite' => ['sqlite', null],
            'sqlsrv' => ['sqlsrv', null],
            'unknown' => ['some-other-driver', null],
        ];
    }

    #[DataProvider('badTotalProvider')]
    public function testBogusTotalIs400(array $query): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsers'] + $query);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    /** @return array<string, array{0: array<string, string>}> */
    public static function badTotalProvider(): array
    {
        return [
            'bogus' => [['page' => '1', 'size' => '2', 'total' => 'bogus']],
            'one' => [['page' => '1', 'size' => '2', 'total' => '1']],
            'zero' => [['page' => '1', 'size' => '2', 'total' => '0']],
            'yes' => [['page' => '1', 'size' => '2', 'total' => 'yes']],
            'empty' => [['page' => '1', 'size' => '2', 'total' => '']],
        ];
    }

    public function testTotalWithoutPageIsIgnoredLikeSize(): void
    {
        // The documented rule (B.6): without page, total is ignored exactly
        // as size is — no paging envelope, no refusal, even for bogus values.
        foreach (['false', 'true', 'bogus'] as $value) {
            [$status, $body] = $this->read($this->config(), ['name' => 'listUsers', 'total' => $value]);
            self::assertSame(200, $status, $value);
            self::assertArrayNotHasKey('page', $body);
            self::assertCount(4, $body['data']);
        }
    }

    /**
     * Runs a total=false paged read and asserts no COUNT SQL executed. The
     * observation lives entirely in the tests: the host's PDO options pass
     * PDO::ATTR_STATEMENT_CLASS naming the recording statement subclass
     * below, which logs the SQL of every statement it executes. Production
     * code needs no test seam for this.
     */
    private function assertNoCountStatementRan(string $totalValue): void
    {
        JaV3TestRecordingStatement::reset();
        $config = $this->config();
        $config['hosts']['main']['options'] = [
            // One-element array: class name only, no constructor arguments
            // (PDO rejects an arguments element for user statements).
            PDO::ATTR_STATEMENT_CLASS => [JaV3TestRecordingStatement::class],
        ];
        [$status, $body] = $this->read($config, ['name' => 'listUsers', 'page' => '1', 'size' => '2', 'total' => $totalValue]);
        self::assertSame(200, $status);
        self::assertSame(true, $body['page']['hasMore']);

        $executed = JaV3TestRecordingStatement::$executedSql;
        self::assertNotEmpty($executed);
        foreach ($executed as $sql) {
            self::assertStringNotContainsString('COUNT(*)', $sql, 'total=false must run no COUNT');
        }
        // The page query itself did run (size + 1 fetch, one statement).
        self::assertCount(1, $executed);
    }

    #[DataProvider('badPagingProvider')]
    public function testInvalidPagingIs400(array $query): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsers'] + $query);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    // -- body reads and batch reads (contract B.2.5/B.2.6) ------------------

    public function testBodyReadAnswersLikeTheGetRead(): void
    {
        [$status, $body] = $this->write($this->config(), json_encode([
            'read' => ['name' => 'getUser', 'params' => ['id' => 3]],
        ]));
        self::assertSame(200, $status);
        self::assertSame([['id' => 3, 'name' => 'carol', 'age' => 20, 'status' => 'inactive']], $body['data']);
    }

    public function testBodyReadWithPagingAndTotalFalse(): void
    {
        [$status, $body] = $this->write($this->config(), json_encode([
            'read' => ['name' => 'listUsers', 'params' => [], 'page' => 2, 'size' => 2, 'total' => false],
        ]));
        self::assertSame(200, $status);
        self::assertSame(['page' => 2, 'size' => 2, 'hasMore' => false], $body['page']);
    }

    public function testBodyReadRefusesTheGetStringFormsForPaging(): void
    {
        foreach ([
            ['read' => ['name' => 'listUsers', 'page' => '1']],
            ['read' => ['name' => 'listUsers', 'page' => 1, 'size' => '2']],
            ['read' => ['name' => 'listUsers', 'page' => 1, 'total' => 'false']],
            ['read' => ['name' => 'listUsers', 'page' => 1.5]],
        ] as $payload) {
            [$status, $body] = $this->write($this->config(), json_encode($payload));
            self::assertSame(400, $status, json_encode($payload));
            self::assertSame('bad_request', $body['code']);
        }
    }

    public function testBodyReadUnknownFieldIs400(): void
    {
        [$status, $body] = $this->write($this->config(), json_encode([
            'read' => ['name' => 'getUser', 'params' => ['id' => 1], 'host' => 'main'],
        ]));
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testWriteQueryInABodyReadIs405(): void
    {
        [$status, $body] = $this->write($this->config(), json_encode([
            'read' => ['name' => 'renameUser', 'params' => ['name' => 'x', 'id' => 1]],
        ]));
        self::assertSame(405, $status);
        self::assertSame('wrong_method', $body['code']);
    }

    public function testMixedBodyShapesAre400(): void
    {
        foreach ([
            ['read' => ['name' => 'getUser', 'params' => ['id' => 1]], 'name' => 'renameUser'],
            ['reads' => [['name' => 'getUser', 'params' => ['id' => 1]]], 'batch' => []],
            ['read' => ['name' => 'getUser', 'params' => ['id' => 1]], 'reads' => []],
        ] as $payload) {
            [$status, $body] = $this->write($this->config(), json_encode($payload));
            self::assertSame(400, $status, json_encode($payload));
            self::assertSame('bad_request', $body['code']);
        }
    }

    public function testUploadsBesideAReadIs400(): void
    {
        [$status, $body] = $this->write($this->config(), json_encode([
            'read' => ['name' => 'getUser', 'params' => ['id' => 1]],
            'uploads' => [['path' => '/storage/doc/x.txt']],
        ]));
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testBodyReadIgnoresTheIdempotencyKey(): void
    {
        $body = json_encode(['read' => ['name' => 'getUser', 'params' => ['id' => 2]]]);
        [$status] = $this->keyedWrite($this->config(), $body, 'conf-body-read');
        self::assertSame(200, $status);
        self::assertSame(0, $this->keyCount(), 'a keyed body read reserves nothing');
    }

    public function testBodyReadAuthHookSeesPostWithOperationRead(): void
    {
        $seen = [];
        $config = $this->config();
        $config['auth']['hook'] = static function (array $context) use (&$seen): bool {
            $seen[] = $context;
            return true;
        };
        [$status] = $this->write($config, json_encode([
            'read' => ['name' => 'getUser', 'params' => ['id' => 1]],
        ]));
        self::assertSame(200, $status);
        self::assertCount(1, $seen);
        self::assertSame('POST', $seen[0]['method']);
        self::assertSame('read', $seen[0]['operation']);
        self::assertSame(false, $seen[0]['is_write']);
        self::assertSame('getUser', $seen[0]['name']);
    }

    public function testBatchReadRunsEntriesIndependently(): void
    {
        [$status, $body] = $this->write($this->config(), json_encode([
            'reads' => [
                ['name' => 'getUser', 'params' => ['id' => 1]],
                ['name' => 'noSuchQuery', 'params' => []],
                ['name' => 'getUser', 'params' => []],
            ],
        ]));
        self::assertSame(200, $status);
        self::assertSame(200, $body['results'][0]['status']);
        self::assertSame(404, $body['results'][1]['status']);
        self::assertSame('unknown_query', $body['results'][1]['body']['code']);
        self::assertSame(400, $body['results'][2]['status']);
    }

    public function testBatchReadEnvelopeBoundsAre400(): void
    {
        foreach ([
            ['reads' => []],
            ['reads' => array_fill(0, 21, ['name' => 'getUser', 'params' => ['id' => 1]])],
            ['reads' => ['name' => 'getUser']],
            ['reads' => [['name' => 'getUser', 'params' => ['id' => 1]], 'nope']],
        ] as $payload) {
            [$status, $body] = $this->write($this->config(), json_encode($payload));
            self::assertSame(400, $status, json_encode($payload));
            self::assertSame('bad_request', $body['code']);
        }
    }

    public function testPageAboveTheCapIsClampedTo10000(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsers', 'page' => '10001', 'size' => '2']);
        self::assertSame(200, $status);
        self::assertSame(10000, $body['page']['page']);
        self::assertSame([], $body['data']);
    }

    /** @return array<string, array{0: array<string, string>}> */
    public static function badPagingProvider(): array
    {
        return [
            'page zero' => [['page' => '0']],
            'page negative' => [['page' => '-1']],
            'page not an integer' => [['page' => '1.5']],
            'page not a number' => [['page' => 'one']],
            'size zero' => [['page' => '1', 'size' => '0']],
            'size not an integer' => [['page' => '1', 'size' => '2.5']],
        ];
    }

    public function testPagedTotalCountsFilteredRows(): void
    {
        [, $body] = $this->read($this->config(), [
            'name' => 'listUsers',
            'filter' => '[{"column":"status","op":"eq","value":"active"}]',
            'page' => '1',
        ]);
        self::assertSame(3, $body['page']['total']);
    }

    // -- filters -----------------------------------------------------------

    #[DataProvider('filterOperatorProvider')]
    public function testFilterOperators(array $filter, array $expectedNames): void
    {
        [$status, $body] = $this->read($this->config(), [
            'name' => 'listUsers',
            'filter' => json_encode([$filter]),
        ]);
        self::assertSame(200, $status);
        self::assertSame($expectedNames, array_column($body['data'], 'name'));
    }

    /** @return array<string, array{0: array<string, mixed>, 1: list<string>}> */
    public static function filterOperatorProvider(): array
    {
        return [
            'eq' => [['column' => 'status', 'op' => 'eq', 'value' => 'inactive'], ['carol']],
            'ne' => [['column' => 'status', 'op' => 'ne', 'value' => 'active'], ['carol']],
            'lt' => [['column' => 'age', 'op' => 'lt', 'value' => 30], ['carol']],
            'lte' => [['column' => 'age', 'op' => 'lte', 'value' => 30], ['alice', 'carol']],
            'gt' => [['column' => 'age', 'op' => 'gt', 'value' => 40], ['dave']],
            'gte' => [['column' => 'age', 'op' => 'gte', 'value' => 40], ['bob', 'dave']],
            'like' => [['column' => 'name', 'op' => 'like', 'value' => '%a%'], ['alice', 'carol', 'dave']],
            'in' => [['column' => 'id', 'op' => 'in', 'value' => [1, 3]], ['alice', 'carol']],
            'notin' => [['column' => 'id', 'op' => 'notin', 'value' => [1, 3]], ['bob', 'dave']],
            'between' => [['column' => 'age', 'op' => 'between', 'value' => [25, 45]], ['alice', 'bob']],
        ];
    }

    public function testSeveralFiltersAreAnded(): void
    {
        [, $body] = $this->read($this->config(), [
            'name' => 'listUsers',
            'filter' => json_encode([
                ['column' => 'status', 'op' => 'eq', 'value' => 'active'],
                ['column' => 'age', 'op' => 'gte', 'value' => 40],
            ]),
        ]);
        self::assertSame(['bob', 'dave'], array_column($body['data'], 'name'));
    }

    public function testFilterValuesStayBound(): void
    {
        [$status, $body] = $this->read($this->config(), [
            'name' => 'listUsers',
            'filter' => json_encode([['column' => 'name', 'op' => 'eq', 'value' => "' OR '1'='1"]]),
        ]);
        self::assertSame(200, $status);
        self::assertSame([], $body['data']);
    }

    #[DataProvider('badFilterProvider')]
    public function testInvalidFiltersAre400(string $filter): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'listUsers', 'filter' => $filter]);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    /** @return array<string, array{0: string}> */
    public static function badFilterProvider(): array
    {
        return [
            'refused column' => [json_encode([['column' => 'created_at', 'op' => 'eq', 'value' => 'x'], ['column' => 'password', 'op' => 'eq', 'value' => 'x']])],
            'unknown operator' => [json_encode([['column' => 'name', 'op' => 'regex', 'value' => '.*']])],
            'injection column' => [json_encode([['column' => 'name; DROP TABLE users--', 'op' => 'eq', 'value' => 'x']])],
            'empty in' => [json_encode([['column' => 'id', 'op' => 'in', 'value' => []]])],
            'between one value' => [json_encode([['column' => 'age', 'op' => 'between', 'value' => [1]]])],
            'array for eq' => [json_encode([['column' => 'age', 'op' => 'eq', 'value' => [1, 2]]])],
            'not an array' => [json_encode(['column' => 'age'])],
            'not json' => ['[nope'],
        ];
    }

    public function testFilterOnAQueryWithoutFilterSupportIs400(): void
    {
        [$status, $body] = $this->read($this->config(), [
            'name' => 'getUser',
            'params' => '{"id":1}',
            'filter' => json_encode([['column' => 'id', 'op' => 'eq', 'value' => 1]]),
        ]);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testFiltersCombineWithParams(): void
    {
        [$status, $body] = $this->read($this->config(), [
            'name' => 'countByStatus',
            'params' => '{"status":"active"}',
            'filter' => json_encode([['column' => 'age', 'op' => 'gt', 'value' => 35]]),
        ]);
        self::assertSame(200, $status);
        self::assertSame(['bob', 'dave'], array_column($body['data'], 'name'));
    }

    // -- writes ------------------------------------------------------------

    public function testWriteRunsAndReportsInsertId(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}');
        self::assertSame(200, $status);
        self::assertSame(1, $body['affected']);
        self::assertSame(5, $body['insertId']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":5}']);
        self::assertSame('eve', $read['data'][0]['name']);
    }

    public function testUpdateWriteReportsAffectedRows(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"name":"renameUser","params":{"id":2,"name":"robert"}}');
        self::assertSame(200, $status);
        self::assertSame(1, $body['affected']);
        self::assertArrayNotHasKey('insertId', $body);
    }

    public function testSingleUpdateAfterInsertReportsNoStaleInsertId(): void
    {
        // Single writes follow the batch rule (contract B.2.2): after an
        // INSERT on the same connection, an UPDATE must not report the
        // connection-scoped lastInsertId().
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [, $insert] = $this->write($config, '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}');
        self::assertSame(5, $insert['insertId']);
        [$status, $body] = $this->write($config, '{"name":"renameUser","params":{"id":2,"name":"robert"}}');
        self::assertSame(200, $status);
        self::assertSame(1, $body['affected']);
        self::assertArrayNotHasKey('insertId', $body);
    }

    public function testWriteQueryCalledWithGetIs405(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'insertUser']);
        self::assertSame(405, $status);
        self::assertSame('wrong_method', $body['code']);
    }

    public function testNonJsonWriteContentTypeIs415(): void
    {
        [$status, $body] = $this->write(
            $this->config(['auth' => ['hook' => static fn (): bool => true]]),
            'name=insertUser',
            'application/x-www-form-urlencoded',
        );
        self::assertSame(415, $status);
        self::assertSame('unsupported_type', $body['code']);
        self::assertSame('Unsupported type', $body['title']);
    }

    public function testJsonMediaTypeWithParametersIsAccepted(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write(
            $config,
            '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}',
            'application/json; charset=utf-8',
        );
        self::assertSame(200, $status);
        self::assertSame(1, $body['affected']);
    }

    public function testMalformedWriteBodyIs400(): void
    {
        [$status, $body] = $this->write($this->config(['auth' => ['hook' => static fn (): bool => true]]), '{nope');
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testWriteQueryWithAFiltersMarkerIs500(): void
    {
        $base = $this->config();
        $base['auth'] = ['hook' => static fn (): bool => true];
        $base['v3']['queries']['badWrite'] = [
            'kind' => 'write',
            'connection' => 'main',
            'sql' => 'UPDATE users SET name = :name WHERE {filters}',
            'params' => ['name'],
        ];
        $config = $base;
        [$status, $body] = $this->write($config, '{"name":"badWrite","params":{"name":"x"}}');
        self::assertSame(500, $status);
        self::assertSame('server_error', $body['code']);
    }

    // -- auth --------------------------------------------------------------

    public function testNoHookLetsReadsRun(): void
    {
        [$status] = $this->read($this->config(), ['name' => 'listUsers']);
        self::assertSame(200, $status);
    }

    public function testNoHookRefusesWritesWith403(): void
    {
        [$status, $body] = $this->write($this->config(), '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}');
        self::assertSame(403, $status);
        self::assertSame('forbidden', $body['code']);
    }

    public function testHookTrueAllows(): void
    {
        [$status] = $this->write(
            $this->config(['auth' => ['hook' => static fn (): bool => true]]),
            '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}',
        );
        self::assertSame(200, $status);
    }

    public function testHookFalseIs403(): void
    {
        [$status, $body] = $this->read($this->config(['auth' => ['hook' => static fn (): bool => false]]), ['name' => 'listUsers']);
        self::assertSame(403, $status);
        self::assertSame('forbidden', $body['code']);
    }

    public function testHookNullIs401(): void
    {
        [$status, $body] = $this->read($this->config(['auth' => ['hook' => static fn (): ?bool => null]]), ['name' => 'listUsers']);
        self::assertSame(401, $status);
        self::assertSame('unauthenticated', $body['code']);
    }

    public function testThrowingHookIs403(): void
    {
        $hook = static function (): bool {
            throw new RuntimeException('boom');
        };
        [$status, $body] = $this->read($this->config(['auth' => ['hook' => $hook]]), ['name' => 'listUsers']);
        self::assertSame(403, $status);
        self::assertSame('forbidden', $body['code']);
    }

    public function testHookReceivesTheV3Context(): void
    {
        $seen = null;
        $hook = static function (array $context) use (&$seen): bool {
            $seen = $context;
            return true;
        };
        $this->read($this->config(['auth' => ['hook' => $hook]]), ['name' => 'getUser', 'params' => '{"id":1}']);
        self::assertSame('GET', $seen['method']);
        self::assertSame('read', $seen['operation']);
        self::assertSame('getUser', $seen['name']);
        self::assertFalse($seen['is_write']);
    }

    public function testV2HookContractStillReturnsABoolean(): void
    {
        self::assertTrue(ja_call_auth_hook(['auth' => ['hook' => static fn (): bool => true]], 'GET', false));
        self::assertFalse(ja_call_auth_hook(['auth' => ['hook' => static fn (): bool => false]], 'GET', false));
    }

    // -- server parameters (contract B.4/B.8) ------------------------------

    public function testServerParameterIsBoundFromTheHookForARead(): void
    {
        $hook = static fn (): array => ['allow' => true, 'params' => ['userId' => 2]];
        [$status, $body] = $this->read($this->config(['auth' => ['hook' => $hook]]), ['name' => 'getOwnUser']);
        self::assertSame(200, $status);
        self::assertSame([['id' => 2, 'name' => 'bob', 'age' => 40, 'status' => 'active']], $body['data']);
    }

    public function testServerParameterIsBoundFromTheHookForAWrite(): void
    {
        $hook = static fn (): array => ['allow' => true, 'params' => ['userId' => 2]];
        $config = $this->config(['auth' => ['hook' => $hook]]);
        [$status, $body] = $this->write($config, '{"name":"renameOwnUser","params":{"name":"robert"}}');
        self::assertSame(200, $status);
        self::assertSame(1, $body['affected']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":2}']);
        self::assertSame('robert', $read['data'][0]['name']);
    }

    public function testClientSentServerParameterIs400(): void
    {
        $hook = static fn (): array => ['allow' => true, 'params' => ['userId' => 2]];
        [$status, $body] = $this->read($this->config(['auth' => ['hook' => $hook]]), ['name' => 'getOwnUser', 'params' => '{"userId":1}']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
        self::assertArrayNotHasKey('detail', $body);
    }

    public function testMissingServerParameterIs403AndNeverRuns(): void
    {
        [$status, $body] = $this->read($this->config(), ['name' => 'getOwnUser']);
        self::assertSame(403, $status);
        self::assertSame('forbidden', $body['code']);
        self::assertArrayNotHasKey('data', $body);
    }

    public function testOldStyleHookStillWorksAndSuppliesNothing(): void
    {
        // The bare boolean still allows a query without server parameters...
        $hook = static fn (): bool => true;
        [$status] = $this->read($this->config(['auth' => ['hook' => $hook]]), ['name' => 'getUser', 'params' => '{"id":1}']);
        self::assertSame(200, $status);

        // ...and supplies nothing, so a server-parameter query is refused.
        [$status, $body] = $this->read($this->config(['auth' => ['hook' => $hook]]), ['name' => 'getOwnUser']);
        self::assertSame(403, $status);
        self::assertSame('forbidden', $body['code']);
    }

    public function testHookSuppliedServerParameterForAClientNameIsNotBound(): void
    {
        // A hook value for a name the query declares only as a client
        // parameter never substitutes for the client's value.
        $hook = static fn (): array => ['allow' => true, 'params' => ['id' => 2]];
        [$status, $body] = $this->read($this->config(['auth' => ['hook' => $hook]]), ['name' => 'getUser', 'params' => '{}']);
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    // -- batch writes (contract B.2.3) --------------------------------------

    public function testBatchTwoStepsCommitInOneTransaction(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}},'
            . '{"name":"insertUser","params":{"name":"frank","age":23,"status":"active"}}'
            . ']}');
        self::assertSame(200, $status);
        self::assertSame([['affected' => 1, 'insertId' => 5], ['affected' => 1, 'insertId' => 6]], $body['results']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":5}']);
        self::assertSame('eve', $read['data'][0]['name']);
    }

    public function testBatchRollsBackWhenAStepFails(): void
    {
        // Step 2 fails at the database (NOT NULL name); step 1 must be gone.
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}},'
            . '{"name":"insertUser","params":{"name":null,"age":23,"status":"active"}}'
            . ']}');
        self::assertSame(500, $status);
        self::assertSame('server_error', $body['code']);
        self::assertSame(1, $body['step']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":5}']);
        self::assertSame([], $read['data']);
    }

    public function testBatchFailedExpectationRollsBackWith409(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}},'
            . '{"name":"renameUser","params":{"name":"robert","id":2},"expect":{"affected":9}}'
            . ']}');
        self::assertSame(409, $status);
        self::assertSame('batch_failed', $body['code']);
        self::assertSame(1, $body['step']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":5}']);
        self::assertSame([], $read['data']);
        [, $bob] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":2}']);
        self::assertSame('bob', $bob['data'][0]['name']);
    }

    public function testBatchInsertIdReferenceBindsTheEarlierId(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}},'
            . '{"name":"renameUser","params":{"name":"evie","id":{"$insertId":0}}}'
            . ']}');
        self::assertSame(200, $status);
        self::assertSame(5, $body['results'][0]['insertId']);
        self::assertSame(1, $body['results'][1]['affected']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":5}']);
        self::assertSame('evie', $read['data'][0]['name']);
    }

    public function testBatchUpdateAfterInsertReportsNoStaleInsertId(): void
    {
        // PDO lastInsertId() is connection-scoped: after step 0's INSERT it
        // still holds step 0's id during step 1's UPDATE. The batch must not
        // report it as step 1's insertId (contract B.2.3).
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}},'
            . '{"name":"renameUser","params":{"name":"robert","id":2}}'
            . ']}');
        self::assertSame(200, $status);
        self::assertSame(5, $body['results'][0]['insertId']);
        self::assertArrayNotHasKey('insertId', $body['results'][1]);
    }

    public function testBatchReferenceToUpdateAfterInsertRollsBackWith409(): void
    {
        // Step 1 (an UPDATE after an INSERT) inserted nothing itself, so a
        // $insertId reference to it must fail and roll the batch back rather
        // than bind step 0's stale id (contract B.2.3).
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}},'
            . '{"name":"renameUser","params":{"name":"robert","id":2}},'
            . '{"name":"renameUser","params":{"name":"x","id":{"$insertId":1}}}'
            . ']}');
        self::assertSame(409, $status);
        self::assertSame('batch_failed', $body['code']);
        self::assertSame(2, $body['step']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":5}']);
        self::assertSame([], $read['data']);
        [, $bob] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":2}']);
        self::assertSame('bob', $bob['data'][0]['name']);
    }

    public function testBatchMissingReferencedInsertIdRollsBackWith409(): void
    {
        // Step 0 is an UPDATE: it reports no insert id, so step 1's reference
        // cannot bind and the batch rolls back.
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"renameUser","params":{"name":"robert","id":2}},'
            . '{"name":"renameUser","params":{"name":"x","id":{"$insertId":0}}}'
            . ']}');
        self::assertSame(409, $status);
        self::assertSame('batch_failed', $body['code']);
        self::assertSame(1, $body['step']);

        [, $bob] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":2}']);
        self::assertSame('bob', $bob['data'][0]['name']);
    }

    public function testBatchForwardInsertIdReferenceIs400BeforeAnythingRuns(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"renameUser","params":{"name":"x","id":{"$insertId":1}}},'
            . '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}'
            . ']}');
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
        self::assertSame(0, $body['step']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":5}']);
        self::assertSame([], $read['data']);
    }

    public function testBatchMixedConnectionsAre400AndNothingRuns(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}},'
            . '{"name":"insertUserOther","params":{"name":"frank","age":23,"status":"active"}}'
            . ']}');
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
        self::assertSame(1, $body['step']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":5}']);
        self::assertSame([], $read['data']);
    }

    public function testBatchReadStepIs400AndNothingRuns(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}},'
            . '{"name":"getUser","params":{"id":1}}'
            . ']}');
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
        self::assertSame(1, $body['step']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":5}']);
        self::assertSame([], $read['data']);
    }

    public function testBatchStepDeniedByTheHookRefusesTheWholeBatch(): void
    {
        $hook = static fn (array $context): bool => ($context['name'] ?? null) !== 'renameUser';
        $config = $this->config(['auth' => ['hook' => $hook]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}},'
            . '{"name":"renameUser","params":{"name":"robert","id":2}}'
            . ']}');
        self::assertSame(403, $status);
        self::assertSame('forbidden', $body['code']);
        self::assertSame(1, $body['step']);

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":5}']);
        self::assertSame([], $read['data']);
    }

    public function testBatchOverFiftyStepsIs400(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        $steps = implode(',', array_fill(0, 51, '{"name":"insertUser","params":{"name":"x","age":1,"status":"active"}}'));
        [$status, $body] = $this->write($config, '{"batch":[' . $steps . ']}');
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
        self::assertArrayNotHasKey('step', $body);
    }

    public function testBatchEmptyIs400(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":[]}');
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testBatchBodyWithNameOrParamsIs400(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"batch":[{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}],"name":"insertUser"}');
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testBatchWithServerAndArrayParametersPerStep(): void
    {
        $hook = static fn (): array => ['allow' => true, 'params' => ['userId' => 2]];
        $config = $this->config(['auth' => ['hook' => $hook]]);
        [$status, $body] = $this->write($config, '{"batch":['
            . '{"name":"deactivateUsers","params":{"ids":[3]}},'
            . '{"name":"renameOwnUser","params":{"name":"robert"}}'
            . ']}');
        self::assertSame(200, $status);
        self::assertSame([1, 1], array_column($body['results'], 'affected'));

        [, $read] = $this->read($config, ['name' => 'getUser', 'params' => '{"id":2}']);
        self::assertSame('robert', $read['data'][0]['name']);
    }

    public function testSingleWriteWithABatchShapedParamObjectIsStill400(): void
    {
        // The $insertId object is only valid inside a batch.
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = $this->write($config, '{"name":"renameUser","params":{"name":"x","id":{"$insertId":0}}}');
        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
        self::assertArrayNotHasKey('step', $body);
    }

    // -- uploads -----------------------------------------------------------

    public function testV3UploadReturns201WithTheV3Body(): void
    {
        [$status, $body] = $this->upload($this->config(['auth' => ['hook' => static fn (): bool => true]]));
        self::assertSame(201, $status);
        self::assertSame('doc', $body['folder']);
        self::assertMatchesRegularExpression('/^[0-9a-f]{32}\.txt$/', $body['file']);
        self::assertSame('/storage/doc/' . $body['file'], $body['url']);
        self::assertSame(5, $body['size']);
        self::assertFileExists($this->uploadDir . DIRECTORY_SEPARATOR . $body['file']);
    }

    public function testV3UploadWithoutHookIs403(): void
    {
        [$status, $body] = $this->upload($this->config());
        self::assertSame(403, $status);
        self::assertSame('forbidden', $body['code']);
        self::assertSame([], glob($this->uploadDir . '/*') ?: []);
    }

    public function testV3UploadWithNullHookIs401(): void
    {
        [$status, $body] = $this->upload($this->config(['auth' => ['hook' => static fn (): ?bool => null]]));
        self::assertSame(401, $status);
        self::assertSame('unauthenticated', $body['code']);
    }

    public function testV3UploadWithDenyingHookIs403(): void
    {
        [$status, $body] = $this->upload($this->config(['auth' => ['hook' => static fn (): bool => false]]));
        self::assertSame(403, $status);
        self::assertSame('forbidden', $body['code']);
    }

    public function testV3UploadTooLargeIs413(): void
    {
        [$status, $body] = $this->upload(
            $this->config(['auth' => ['hook' => static fn (): bool => true]]),
            'big.txt',
            str_repeat('A', 200),
        );
        self::assertSame(413, $status);
        self::assertSame('too_large', $body['code']);
    }

    public function testV3UploadBadTypeIs415(): void
    {
        [$status, $body] = $this->upload(
            $this->config(['auth' => ['hook' => static fn (): bool => true]]),
            'shell.php',
            '<?php echo 1;',
        );
        self::assertSame(415, $status);
        self::assertSame('unsupported_type', $body['code']);
    }

    public function testV3UploadSpoofedMimeIs415(): void
    {
        [$status, $body] = $this->upload(
            $this->config(['auth' => ['hook' => static fn (): bool => true]]),
            'fake.txt',
            "\x00\x01binary",
        );
        self::assertSame(415, $status);
        self::assertSame('unsupported_type', $body['code']);
    }

    public function testV3UploadOversizeImageIs413(): void
    {
        // A real 2x2 PNG against a 1x1 image limit: the contract maps an
        // over-limit image to 413 too_large, like an oversize file.
        $config = $this->config([
            'auth' => ['hook' => static fn (): bool => true],
            'uploads' => [
                'types' => ['image' => [
                    'extensions' => ['png'],
                    'mime_types' => ['image/png'],
                    'max_size' => 100000,
                    'max_width' => 1,
                    'max_height' => 1,
                ]],
            ],
        ]);
        [$status, $body] = $this->upload($config, 'wide.png', $this->makePng(2, 2), 'image');
        self::assertSame(413, $status);
        self::assertSame('too_large', $body['code']);
        self::assertSame([], glob($this->uploadDir . '/*') ?: []);
    }

    /** A real truecolor PNG of the given size (the PNG CRC-32 equals hash('crc32b')). */
    private function makePng(int $width, int $height): string
    {
        $raw = '';
        for ($y = 0; $y < $height; $y++) {
            $raw .= "\x00" . str_repeat("\xff\x00\x00", $width);
        }
        $ihdr = pack('N2C5', $width, $height, 8, 2, 0, 0, 0);
        $chunk = static fn (string $type, string $data): string =>
            pack('N', strlen($data)) . $type . $data . hash('crc32b', $type . $data, true);

        return "\x89PNG\r\n\x1a\n"
            . $chunk('IHDR', $ihdr)
            . $chunk('IDAT', (string) gzcompress($raw))
            . $chunk('IEND', '');
    }

    public function testV3UploadUndecodableImageIs415(): void
    {
        // Allowed extension and sniffed MIME, but the image does not decode.
        $config = $this->config([
            'auth' => ['hook' => static fn (): bool => true],
            'uploads' => [
                'types' => ['image' => [
                    'extensions' => ['png'],
                    'mime_types' => ['image/png'],
                    'max_size' => 100000,
                    'max_width' => 1,
                    'max_height' => 1,
                ]],
            ],
        ]);
        [$status, $body] = $this->upload($config, 'fake.png', "\x89PNG\r\n\x1a\n" . str_repeat("\x00", 8), 'image');
        self::assertSame(415, $status);
        self::assertSame('unsupported_type', $body['code']);
    }

    /**
     * @return array{0: int, 1: array}
     */
    private function upload(array $config, string $name = 'notes.txt', string $content = "hello", ?string $type = null): array
    {
        $tmp = (string) tempnam(sys_get_temp_dir(), 'ja_v3_file_');
        file_put_contents($tmp, $content);
        $this->tempFiles[] = $tmp;

        $files = [
            'file' => [
                'name' => $name,
                'type' => 'application/octet-stream',
                'tmp_name' => $tmp,
                'error' => UPLOAD_ERR_OK,
                'size' => 1,
            ],
        ];

        $post = ['folder' => 'doc'];
        if ($type !== null) {
            $post['type'] = $type;
        }
        [$status, $body] = ja_handle_upload_v3($config, $files, $post, false);
        return [$status, $body];
    }

    // -- idempotency keys (contract B.2.4) ------------------------------------

    private function allowConfig(): array
    {
        return $this->config(['auth' => ['hook' => static fn (array $ctx): bool => true]]);
    }

    public function testFirstKeyedWriteStoresAndReturnsNormally(): void
    {
        [$status, $body] = $this->keyedWrite(
            $this->allowConfig(),
            '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}',
            'order-1001',
        );
        self::assertSame(200, $status);
        self::assertSame(1, $body['affected']);
        self::assertArrayHasKey('insertId', $body);
        self::assertSame(5, $this->userCount());
        self::assertSame(1, $this->keyCount());
    }

    public function testRepeatWithSameKeyReplaysStoredBodyAndInsertsNoSecondRow(): void
    {
        $bodyJson = '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}';
        [$status1, $body1] = $this->keyedWrite($this->allowConfig(), $bodyJson, 'order-1002');

        [$status2, $body2, , $headers] = $this->keyedWrite($this->allowConfig(), $bodyJson, 'order-1002');

        self::assertSame(200, $status1);
        self::assertSame(200, $status2);
        self::assertSame($body1, $body2);
        self::assertSame('true', $headers['Idempotency-Replayed'] ?? null);
        self::assertSame(5, $this->userCount());
        self::assertSame(1, $this->keyCount());
    }

    public function testSameKeyWithDifferentParamsIs409Mismatch(): void
    {
        $this->keyedWrite(
            $this->allowConfig(),
            '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}',
            'order-1003',
        );

        [$status, $body] = $this->keyedWrite(
            $this->allowConfig(),
            '{"name":"insertUser","params":{"name":"frank","age":23,"status":"active"}}',
            'order-1003',
        );

        self::assertSame(409, $status);
        self::assertSame('idempotency_mismatch', $body['code']);
        self::assertArrayNotHasKey('affected', $body);
        self::assertSame(5, $this->userCount());
    }

    public function testFailedKeyedWriteLeavesNoKeyBehind(): void
    {
        // Step 1 violates NOT NULL on name, so the whole keyed write fails.
        [$status] = $this->keyedWrite(
            $this->allowConfig(),
            '{"batch":[{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}},'
            . '{"name":"insertUser","params":{"name":null,"age":23,"status":"active"}}]}',
            'order-1004',
        );
        self::assertSame(500, $status);
        self::assertSame(0, $this->keyCount());
        self::assertSame(4, $this->userCount());

        // The same key may be retried: the failed attempt stored nothing.
        [$retryStatus] = $this->keyedWrite(
            $this->allowConfig(),
            '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}',
            'order-1004',
        );
        self::assertSame(200, $retryStatus);
        self::assertSame(1, $this->keyCount());
        self::assertSame(5, $this->userCount());
    }

    public function testHeaderWithoutAConfiguredTableIs400AndNothingRuns(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (array $ctx): bool => true]]);
        $config['hosts']['main']['idempotency_table'] = null;

        [$status, $body] = $this->keyedWrite(
            $config,
            '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}',
            'order-1005',
        );

        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
        self::assertSame(4, $this->userCount());
    }

    public function testBatchWithAKeyReplaysTheWholeResultsArray(): void
    {
        $batchJson = '{"batch":[{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}},'
            . '{"name":"insertUser","params":{"name":"frank","age":23,"status":"active"}}]}';

        [$status1, $body1] = $this->keyedWrite($this->allowConfig(), $batchJson, 'batch-2001');
        [$status2, $body2, , $headers] = $this->keyedWrite($this->allowConfig(), $batchJson, 'batch-2001');

        self::assertSame(200, $status1);
        self::assertSame(200, $status2);
        self::assertSame($body1, $body2);
        self::assertCount(2, $body2['results']);
        self::assertSame('true', $headers['Idempotency-Replayed'] ?? null);
        self::assertSame(6, $this->userCount());
        self::assertSame(1, $this->keyCount());
    }

    public function testDeniedCallerGets403EvenForAStoredKey(): void
    {
        $bodyJson = '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}';
        $this->keyedWrite($this->allowConfig(), $bodyJson, 'order-1006');

        $denyConfig = $this->config(['auth' => ['hook' => static fn (array $ctx): bool => false]]);
        [$status, $body] = $this->keyedWrite($denyConfig, $bodyJson, 'order-1006');

        self::assertSame(403, $status);
        self::assertSame('forbidden', $body['code']);
        self::assertSame(5, $this->userCount());
    }

    public function testMalformedKeyIs400(): void
    {
        foreach (['', 'has space', str_repeat('a', 129), "tab\tkey"] as $badKey) {
            [$status, $body] = $this->keyedWrite(
                $this->allowConfig(),
                '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}',
                $badKey,
            );
            self::assertSame(400, $status, 'key: ' . $badKey);
            self::assertSame('bad_request', $body['code']);
        }
        self::assertSame(4, $this->userCount());
    }

    public function testInvalidTableIdentifierIs500(): void
    {
        $config = $this->allowConfig();
        $config['hosts']['main']['idempotency_table'] = 'keys; DROP TABLE users';

        [$status, $body] = $this->keyedWrite(
            $config,
            '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}',
            'order-1007',
        );

        self::assertSame(500, $status);
        self::assertSame('server_error', $body['code']);
        self::assertSame(4, $this->userCount());
    }

    public function testInProgressKeyIs409(): void
    {
        // A committed row with no body yet is a request still running
        // (contract B.2.4): the repeat must not run and must not replay.
        $pdo = new PDO('sqlite:' . $this->dbFile);
        $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
        $pdo->exec("INSERT INTO ja_idempotency_keys (idempotency_key, fingerprint, response_body, created_at)
            VALUES ('order-1008', 'pending', NULL, '2026-01-01 00:00:00')");

        $fingerprint = ja_v3_fingerprint([[
            'name' => 'insertUser',
            'params' => ['name' => 'eve', 'age' => 22, 'status' => 'active'],
            'server' => [],
        ]]);
        $update = $pdo->prepare('UPDATE ja_idempotency_keys SET fingerprint = ? WHERE idempotency_key = ?');
        $update->execute([$fingerprint, 'order-1008']);

        [$status, $body] = $this->keyedWrite(
            $this->allowConfig(),
            '{"name":"insertUser","params":{"name":"eve","age":22,"status":"active"}}',
            'order-1008',
        );

        self::assertSame(409, $status);
        self::assertSame('idempotency_in_progress', $body['code']);
        self::assertSame(4, $this->userCount());
    }

    public function testServerParamsArePartOfTheFingerprint(): void
    {
        // Same key and client params, but the hook supplies a different
        // server value on the repeat: it must mismatch, never replay.
        $config = $this->config([
            'auth' => ['hook' => static fn (array $ctx): array => ['allow' => true, 'params' => ['userId' => 2]]],
        ]);
        [$status1] = $this->keyedWrite($config, '{"name":"renameOwnUser","params":{"name":"robert"}}', 'own-3001');
        self::assertSame(200, $status1);

        $otherConfig = $this->config([
            'auth' => ['hook' => static fn (array $ctx): array => ['allow' => true, 'params' => ['userId' => 3]]],
        ]);
        [$status2, $body2] = $this->keyedWrite($otherConfig, '{"name":"renameOwnUser","params":{"name":"robert"}}', 'own-3001');

        self::assertSame(409, $status2);
        self::assertSame('idempotency_mismatch', $body2['code']);
    }

    public function testReadIgnoresTheHeader(): void
    {
        [$status, $body] = ja_handle_query_v3(
            $this->config(),
            'GET',
            ['name' => 'getUser', 'params' => '{"id":1}'],
            null,
            null,
            'not a valid key at all',
        );
        self::assertSame(200, $status);
        self::assertSame('alice', $body['data'][0]['name']);
        self::assertSame(0, $this->keyCount());
    }

    public function testUploadWithTheHeaderIs400(): void
    {
        $tmp = (string) tempnam(sys_get_temp_dir(), 'ja_v3_file_');
        file_put_contents($tmp, 'hello');
        $this->tempFiles[] = $tmp;
        $files = ['file' => ['name' => 'notes.txt', 'type' => 'text/plain', 'tmp_name' => $tmp, 'error' => UPLOAD_ERR_OK, 'size' => 5]];

        [$status, $body] = ja_handle_upload_v3($this->allowConfig(), $files, ['folder' => 'doc'], false, 'order-1009');

        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    // -- query time limits and request ids (contract B.3.1/B.8) -------------

    public function testTimeoutErrorClassification(): void
    {
        // pgsql statement_timeout: SQLSTATE 57014.
        $pgsql = new PDOException('canceling statement due to statement timeout');
        $pgsql->errorInfo = ['57014', 0, 'canceling statement due to statement timeout'];
        self::assertTrue(ja_v3_is_timeout_error($pgsql));

        // MySQL MAX_EXECUTION_TIME expiry: error 3024 / HY000.
        $mysql = new PDOException('Query execution was interrupted, maximum statement execution time exceeded');
        $mysql->errorInfo = ['HY000', 3024, 'Query execution was interrupted'];
        self::assertTrue(ja_v3_is_timeout_error($mysql));

        // sqlsrv "Query timeout expired": SQLSTATE HYT00.
        $sqlsrv = new PDOException('Query timeout expired');
        $sqlsrv->errorInfo = ['HYT00', 0, 'Query timeout expired'];
        self::assertTrue(ja_v3_is_timeout_error($sqlsrv));

        // SQL Server error 105 is "Unclosed quotation mark" -- a syntax
        // error, never a timeout.
        $sql105 = new PDOException('Unclosed quotation mark after the character string');
        $sql105->errorInfo = ['HY000', 105, "Unclosed quotation mark after the character string ''."];
        self::assertFalse(ja_v3_is_timeout_error($sql105));

        // An ordinary failure is never a timeout.
        $other = new PDOException('no such table: users');
        $other->errorInfo = ['42S02', 1146, 'Table does not exist'];
        self::assertFalse(ja_v3_is_timeout_error($other));

        self::assertTrue(ja_v3_timeout_supported_driver('pgsql'));
        self::assertTrue(ja_v3_timeout_supported_driver('MySQL'));
        self::assertTrue(ja_v3_timeout_supported_driver('sqlsrv'));
        self::assertFalse(ja_v3_timeout_supported_driver('sqlite'));
        self::assertFalse(ja_v3_timeout_supported_driver('oci'));
    }

    public function testTimeoutStatementText(): void
    {
        // pgsql: bare milliseconds, no quoting (an unquoted unit suffix
        // such as 30s is a syntax error in PostgreSQL).
        self::assertSame('SET LOCAL statement_timeout = 30000', ja_v3_timeout_statement('pgsql', 30, 'select'));
        self::assertSame('SET LOCAL statement_timeout = 1000', ja_v3_timeout_statement('PgSQL', 1, 'update'));
        // mysql: SELECTs only, milliseconds.
        self::assertSame('SET SESSION MAX_EXECUTION_TIME = 30000', ja_v3_timeout_statement('mysql', 30, 'select'));
        self::assertNull(ja_v3_timeout_statement('mysql', 30, 'update'));
        self::assertNull(ja_v3_timeout_statement('mysql', 30, ''));
        // sqlsrv: no SQL statement (the query-timeout attribute carries it).
        self::assertNull(ja_v3_timeout_statement('sqlsrv', 30, 'select'));
        // sqlite and unknown drivers: nothing is enforced.
        self::assertNull(ja_v3_timeout_statement('sqlite', 30, 'select'));
        self::assertNull(ja_v3_timeout_statement('oci', 30, 'select'));
        self::assertNull(ja_v3_timeout_statement('', 30, 'select'));
    }

    public function testTimeoutResolution(): void
    {
        $queryDef = ['timeout' => 7];
        self::assertSame(7, ja_v3_query_timeout($this->config(), $queryDef));

        $config = $this->config();
        $config['v3']['query_timeout'] = 30;
        self::assertSame(30, ja_v3_query_timeout($config, []));
        self::assertSame(7, ja_v3_query_timeout($config, $queryDef));

        // Invalid configured values are treated as unset at request time.
        self::assertNull(ja_v3_query_timeout($this->config(), ['timeout' => 0]));
        self::assertNull(ja_v3_query_timeout($this->config(), ['timeout' => -1]));
        self::assertNull(ja_v3_query_timeout($this->config(), ['timeout' => 'soon']));
        self::assertSame(5, ja_v3_query_timeout($this->config(), ['timeout' => '5']));
    }

    public function testQueryWithTimeoutStillRuns(): void
    {
        // sqlite enforces nothing (documented), so a configured limit must
        // not change the answer.
        $config = $this->config();
        $config['v3']['queries']['getUser']['timeout'] = 30;
        [$status, $body, , $extra] = ja_handle_query_v3($config, 'GET', ['name' => 'getUser', 'params' => '{"id":2}'], null, null, null, 'php-timeout-1');
        self::assertSame(200, $status);
        self::assertSame('bob', $body['data'][0]['name']);
        self::assertSame('php-timeout-1', $extra['X-Request-Id']);
    }

    public function testRequestIdEchoAndGeneration(): void
    {
        $config = $this->config();
        [, , , $extra] = ja_handle_query_v3($config, 'GET', ['name' => 'getUser', 'params' => '{"id":2}'], null, null, null, 'valid.id_1-2');
        self::assertSame('valid.id_1-2', $extra['X-Request-Id']);

        [, , , $extra] = ja_handle_query_v3($config, 'GET', ['name' => 'getUser', 'params' => '{"id":2}'], null, null, null, 'has spaces!');
        self::assertMatchesRegularExpression('/^[0-9a-f]{32}$/', $extra['X-Request-Id']);

        [, , , $extra] = ja_handle_query_v3($config, 'GET', ['name' => 'getUser', 'params' => '{"id":2}']);
        self::assertMatchesRegularExpression('/^[0-9a-f]{32}$/', $extra['X-Request-Id']);
    }

    public function testRequestIdReachesTheAuthHookContext(): void
    {
        $seen = null;
        $config = $this->config();
        $config['auth'] = ['hook' => static function (array $context) use (&$seen): bool {
            $seen = $context['request_id'] ?? null;
            return true;
        }];
        ja_handle_query_v3($config, 'GET', ['name' => 'getUser', 'params' => '{"id":2}'], null, null, null, 'hook-ctx-1');
        self::assertSame('hook-ctx-1', $seen);
    }
}

/**
 * Test-only PDO statement subclass, passed through the host's PDO options
 * as PDO::ATTR_STATEMENT_CLASS by the paging tests: it records the SQL of
 * every statement it executes, so a test can prove total=false ran no
 * COUNT. It lives entirely under src/adapters/php/tests; production code never names
 * it and needs no test seam. (Transaction boundaries are asserted by the
 * JSP and .NET suites, not here.)
 */
final class JaV3TestRecordingStatement extends PDOStatement
{
    /** @var list<string> */
    public static array $executedSql = [];

    public static function reset(): void
    {
        self::$executedSql = [];
    }

    public function execute(?array $params = null): bool
    {
        self::$executedSql[] = $this->queryString;
        return parent::execute($params);
    }
}
