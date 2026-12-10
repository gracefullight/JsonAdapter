<?php

declare(strict_types=1);

use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * Covers the query contract in docs/backend-contract.md against SQLite:
 * allowlist enforcement, parameterized values, filter rules, the method/type
 * matrix, the auth hook, paging bounds and the error shape.
 */
final class AdapterTest extends TestCase
{
    private string $dbFile;

    protected function setUp(): void
    {
        $this->dbFile = (string) tempnam(sys_get_temp_dir(), 'ja_test_db_');
        $pdo = new PDO('sqlite:' . $this->dbFile);
        $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
        $pdo->exec('CREATE TABLE users (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            age INTEGER,
            created_at TEXT
        )');
        $insert = $pdo->prepare('INSERT INTO users (name, age, created_at) VALUES (?, ?, ?)');
        $insert->execute(['alice', 30, '2026-01-01']);
        $insert->execute(['bob', 40, '2026-02-01']);
        $insert->execute(['carol', 20, '2026-03-01']);
        $insert->execute(['dave', 50, '2026-04-01']);
    }

    protected function tearDown(): void
    {
        if (is_file($this->dbFile)) {
            @unlink($this->dbFile);
        }
    }

    private function config(array $overrides = []): array
    {
        $config = [
            'debug' => false,
            'log' => null,
            'default_host' => 'main',
            'auth' => ['hook' => null],
            'paging' => ['default_size' => 2, 'max_size' => 3],
            'filters' => ['max_in_values' => 3],
            'hosts' => [
                'main' => [
                    'dsn' => 'sqlite:' . $this->dbFile,
                    'queries' => [
                        'getUser' => [
                            'sql' => 'SELECT id, name, age FROM users WHERE id = ?',
                            'filters' => ['id', 'name', 'age'],
                        ],
                        'listUsers' => [
                            'sql' => 'SELECT id, name, age FROM users WHERE {filters}',
                            'filters' => ['id', 'name', 'age', 'created_at'],
                        ],
                        'insertUser' => [
                            'sql' => 'INSERT INTO users (name, age) VALUES (?, ?)',
                            'write' => true,
                        ],
                        'updateUser' => [
                            'sql' => 'UPDATE users SET name = ? WHERE {filters}',
                            'write' => true,
                            'filters' => ['id', 'name'],
                        ],
                        'deleteUser' => [
                            'sql' => 'DELETE FROM users WHERE {filters}',
                            'write' => true,
                            'filters' => ['id'],
                        ],
                        // no {filters} marker: filters must be refused
                        'customReport' => [
                            'sql' => 'SELECT name FROM users WHERE age > ?',
                            'custom' => true,
                            'filters' => ['age'],
                        ],
                    ],
                ],
            ],
        ];

        return array_replace_recursive($config, $overrides);
    }

    /**
     * @return array{0: int, 1: array}
     */
    private function query(string $method, array $payload): array
    {
        return ja_handle_query($this->config(), $method, $payload);
    }

    public function testAllowlistedReadQueryRuns(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_host' => 'main',
            'ja_type' => 'getDBFunc',
            'ja_name' => 'getUser',
            'ja_param' => [2],
        ]);
        self::assertSame(200, $status);
        self::assertSame(1, $body['code']);
        self::assertSame('bob', $body['data'][0]['name']);
    }

    public function testUnknownQueryNameIsRefused(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'dropEverything',
        ]);
        self::assertSame(200, $status);
        self::assertSame(0, $body['code']);
        self::assertSame('unknown query', $body['message']);
    }

    public function testUnknownHostIsRefused(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_host' => 'other',
            'ja_type' => 'getDBFunc',
            'ja_name' => 'getUser',
            'ja_param' => [1],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('unknown host', $body['message']);
    }

    public function testMissingHostFallsBackToConfiguredDefault(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'getUser',
            'ja_param' => [1],
        ]);
        self::assertSame(1, $body['code']);
    }

    public function testMissingJaTypeIsRefused(): void
    {
        [$status, $body] = $this->query('GET', ['ja_name' => 'getUser', 'ja_param' => [1]]);
        self::assertSame(0, $body['code']);
        self::assertSame('bad request', $body['message']);
    }

    public function testFilterWithDisallowedColumnIsRefused(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_filter' => [
                ['column' => 'password_hash', 'sign' => 'eq', 'value' => 'x', 'format' => ''],
            ],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('invalid filter', $body['message']);
    }

    public function testFilterWithDisallowedSignIsRefused(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_filter' => [
                ['column' => 'age', 'sign' => 'regex', 'value' => '.*', 'format' => ''],
            ],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('invalid filter', $body['message']);
    }

    public function testFilterValueInjectionStaysParameterized(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_filter' => [
                ['column' => 'name', 'sign' => 'eq', 'value' => "' OR '1'='1", 'format' => ''],
            ],
        ]);
        self::assertSame(1, $body['code']);
        self::assertSame([], $body['data']);

        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
        ]);
        self::assertCount(4, $body['data']);
    }

    public function testFilterColumnInjectionIsRefusedAndHarmless(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_filter' => [
                ['column' => 'name; DROP TABLE users--', 'sign' => 'eq', 'value' => 'x', 'format' => ''],
            ],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('invalid filter', $body['message']);

        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
        ]);
        self::assertCount(4, $body['data']);
    }

    public function testParamInjectionStaysParameterized(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'getUser',
            'ja_param' => ["' OR 1=1; DROP TABLE users--"],
        ]);
        self::assertSame(1, $body['code']);
        self::assertSame([], $body['data']);

        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
        ]);
        self::assertCount(4, $body['data']);
    }

    public function testCustomTypeIsRefusedByDefault(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBCust',
            'ja_name' => 'getUser',
            'ja_param' => [1],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('query type not allowed', $body['message']);
    }

    public function testCustomTypeRunsWhenTheQueryIsMarked(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBCust',
            'ja_name' => 'customReport',
            'ja_param' => [25],
        ]);
        self::assertSame(1, $body['code']);
        self::assertCount(3, $body['data']);
    }

    public function testWriteIsRefusedWithoutAuthHook(): void
    {
        [$status, $body] = $this->query('POST', [
            'ja_type' => 'setDBFunc',
            'ja_name' => 'insertUser',
            'ja_param' => ['eve', 99],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('unauthorized', $body['message']);

        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
        ]);
        self::assertCount(4, $body['data']);
    }

    public function testWriteIsRefusedWhenTheHookDenies(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => false]]);
        [$status, $body] = ja_handle_query($config, 'POST', [
            'ja_type' => 'setDBFunc',
            'ja_name' => 'insertUser',
            'ja_param' => ['eve', 99],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('unauthorized', $body['message']);
    }

    public function testWriteRunsWhenTheHookAllows(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = ja_handle_query($config, 'POST', [
            'ja_type' => 'setDBFunc',
            'ja_name' => 'insertUser',
            'ja_param' => ['eve', 99],
        ]);
        self::assertSame(1, $body['code']);
        self::assertSame(1, $body['data']['affected']);
        self::assertArrayHasKey('insert_id', $body['data']);
    }

    public function testHookDenialBlocksReadsToo(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => false]]);
        [$status, $body] = ja_handle_query($config, 'GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('unauthorized', $body['message']);
    }

    public function testHookReceivesRequestContext(): void
    {
        $seen = null;
        $config = $this->config(['auth' => ['hook' => static function (array $context) use (&$seen): bool {
            $seen = $context;
            return true;
        }]]);
        ja_handle_query($config, 'POST', [
            'ja_type' => 'setDBFunc',
            'ja_name' => 'insertUser',
            'ja_param' => ['eve', 99],
        ]);
        self::assertSame('POST', $seen['method']);
        self::assertTrue($seen['is_write']);
    }

    public function testGetCannotRunAWriteType(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'setDBFunc',
            'ja_name' => 'insertUser',
            'ja_param' => ['eve', 99],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('query type not allowed', $body['message']);
    }

    public function testGetCannotRunAWriteMarkedQuery(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'updateUser',
            'ja_param' => ['hax'],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('query type not allowed', $body['message']);
    }

    public function testPostCannotRunAReadQuery(): void
    {
        [$status, $body] = $this->query('POST', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'getUser',
            'ja_param' => [1],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('query type not allowed', $body['message']);
    }

    public function testUnsupportedMethodIsRefused(): void
    {
        [$status, $body] = $this->query('PATCH', [
            'ja_type' => 'setDBFunc',
            'ja_name' => 'insertUser',
        ]);
        self::assertSame(405, $status);
        self::assertSame(0, $body['code']);
    }

    public function testPagingCapsThePageSize(): void
    {
        // The client serializes paging: { page: 1, size: 100 } as
        // ja_paging[page]=1&ja_paging[size]=100; parse_str hands the adapter
        // string values.
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_paging' => ['page' => '1', 'size' => '100'],
        ]);
        self::assertSame(1, $body['code']);
        self::assertSame(3, $body['page']['size']);
        self::assertSame(4, $body['page']['total']);
        self::assertSame(2, $body['page']['total_pages']);
        self::assertCount(3, $body['data']);
    }

    public function testPagingServesTheSecondPage(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_paging' => ['page' => '2'],
        ]);
        self::assertSame(1, $body['code']);
        self::assertSame(2, $body['page']['size']);
        self::assertCount(2, $body['data']);
        self::assertSame(4, $body['page']['total']);
    }

    public function testPagingTrueUsesPageOneAndTheDefaultSize(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_paging' => 'true',
        ]);
        self::assertSame(1, $body['code']);
        self::assertSame(1, $body['page']['page']);
        self::assertSame(2, $body['page']['size']);
        self::assertCount(2, $body['data']);
        self::assertSame(4, $body['page']['total']);
    }

    public function testPagingCountsFilteredRows(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_paging' => 'true',
            'ja_filter' => [
                ['column' => 'age', 'sign' => 'gt', 'value' => 25, 'format' => ''],
            ],
        ]);
        self::assertSame(1, $body['code']);
        self::assertSame(3, $body['page']['total']);
    }

    #[DataProvider('pagingQueryStringProvider')]
    public function testPagingFlagFromGetQueryString(mixed $paging, bool $paged, int $rowCount, array $expectedPage): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_paging' => $paging,
        ]);

        self::assertSame(200, $status);
        self::assertSame(1, $body['code']);
        self::assertCount($rowCount, $body['data']);

        if ($paged) {
            self::assertIsArray($body['page']);
            self::assertSame($expectedPage['page'], $body['page']['page']);
            self::assertSame($expectedPage['size'], $body['page']['size']);
            self::assertSame($expectedPage['total'], $body['page']['total']);
            self::assertSame($expectedPage['total_pages'], $body['page']['total_pages']);
        } else {
            self::assertArrayNotHasKey('page', $body);
        }
    }

    /**
     * GET ja_paging query-string shapes: the strings "false", "0" and
     * "true", and the ja_paging[page]/ja_paging[size] object. parse_str
     * hands the adapter strings and arrays, so the literal "false" must
     * not turn paging on.
     *
     * @return array<string, array{0: mixed, 1: bool, 2: int, 3: array<string, int>}>
     */
    public static function pagingQueryStringProvider(): array
    {
        return [
            'false string turns paging off' => ['false', false, 4, []],
            'zero string turns paging off' => ['0', false, 4, []],
            'true string turns paging on' => ['true', true, 2, ['page' => 1, 'size' => 2, 'total' => 4, 'total_pages' => 2]],
            'page/size object turns paging on' => [['page' => '2', 'size' => '5'], true, 1, ['page' => 2, 'size' => 3, 'total' => 4, 'total_pages' => 2]],
        ];
    }

    public function testInFilterRefusesListsOverTheCap(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_filter' => [
                ['column' => 'id', 'sign' => 'in', 'value' => [1, 2, 3, 4], 'format' => ''],
            ],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('invalid filter', $body['message']);
    }

    public function testInFilterRunsWhenWithinTheCap(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_filter' => [
                ['column' => 'id', 'sign' => 'i', 'value' => [1, 2], 'format' => ''],
            ],
        ]);
        self::assertSame(1, $body['code']);
        self::assertCount(2, $body['data']);
    }

    public function testBetweenFilterNeedsExactlyTwoValues(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_filter' => [
                ['column' => 'age', 'sign' => 'btw', 'value' => [20], 'format' => ''],
            ],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('invalid filter', $body['message']);
    }

    public function testFiltersAreRefusedWithoutAMarker(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = ja_handle_query($config, 'PUT', [
            'ja_type' => 'setDBFunc',
            'ja_name' => 'insertUser',
            'ja_param' => ['eve', 1],
            'ja_filter' => [
                ['column' => 'id', 'sign' => 'eq', 'value' => 1, 'format' => ''],
            ],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('invalid filter', $body['message']);
    }

    public function testCustomQueryWithoutMarkerRefusesFilters(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBCust',
            'ja_name' => 'customReport',
            'ja_param' => [25],
            'ja_filter' => [
                ['column' => 'age', 'sign' => 'lt', 'value' => 40, 'format' => ''],
            ],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('invalid filter', $body['message']);
    }

    public function testPutUpdateWithFiltersRuns(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = ja_handle_query($config, 'PUT', [
            'ja_type' => 'setDBFunc',
            'ja_name' => 'updateUser',
            'ja_param' => ['renamed'],
            'ja_filter' => [
                ['column' => 'id', 'sign' => 'eq', 'value' => 2, 'format' => ''],
            ],
        ]);
        self::assertSame(1, $body['code']);
        self::assertSame(1, $body['data']['affected']);

        [$status, $body] = ja_handle_query($config, 'GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'getUser',
            'ja_param' => [2],
        ]);
        self::assertSame('renamed', $body['data'][0]['name']);
    }

    public function testDeleteWithFiltersRuns(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = ja_handle_query($config, 'DELETE', [
            'ja_type' => 'setDBFunc',
            'ja_name' => 'deleteUser',
            'ja_param' => [],
            'ja_filter' => [
                ['column' => 'id', 'sign' => 'eq', 'value' => 3, 'format' => ''],
            ],
        ]);
        self::assertSame(1, $body['code']);
        self::assertSame(1, $body['data']['affected']);
    }

    public function testParamCountMismatchIsRefused(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'getUser',
            'ja_param' => [1, 2],
        ]);
        self::assertSame(0, $body['code']);
        self::assertSame('invalid parameter', $body['message']);
    }

    public function testFlatObjectParamsBindInKeyOrder(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = ja_handle_query($config, 'POST', [
            'ja_type' => 'setDBFunc',
            'ja_name' => 'insertUser',
            'ja_param' => [['name' => 'flat', 'age' => 7]],
        ]);
        self::assertSame(1, $body['code']);
        self::assertSame(1, $body['data']['affected']);
    }

    public function testDateFormatHintNormalizesTheValue(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_filter' => [
                ['column' => 'created_at', 'sign' => 'eq', 'value' => '2026-01-01 10:00:00', 'format' => 'DATE'],
            ],
        ]);
        self::assertSame(1, $body['code']);
        self::assertCount(1, $body['data']);
        self::assertSame('alice', $body['data'][0]['name']);
    }

    public function testUnknownFormatHintIsIgnored(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_filter' => [
                ['column' => 'created_at', 'sign' => 'eq', 'value' => '2026-01-01 10:00:00', 'format' => 'NOPE'],
            ],
        ]);
        self::assertSame(1, $body['code']);
        self::assertSame([], $body['data']);
    }

    public function testErrorShapeIsConsistent(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'nope',
        ]);
        self::assertSame(200, $status);
        self::assertSame(['code', 'message'], array_keys($body));
        self::assertSame(0, $body['code']);
        self::assertNotSame('', $body['message']);
    }

    public function testDetailIsOnlyExposedWithDebug(): void
    {
        [$status, $body] = $this->query('GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'nope',
        ]);
        self::assertArrayNotHasKey('detail', $body);

        $config = $this->config(['debug' => true]);
        [$status, $body] = ja_handle_query($config, 'GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'nope',
        ]);
        self::assertArrayHasKey('detail', $body);
    }
}
