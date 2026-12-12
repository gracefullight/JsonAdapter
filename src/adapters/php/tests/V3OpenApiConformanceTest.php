<?php

declare(strict_types=1);

use JsonSchema\Validator;
use PHPUnit\Framework\TestCase;
use Symfony\Component\Yaml\Yaml;

/**
 * Pins the adapter's real v3 responses to docs/openapi-v3.yaml: read, paged
 * read, write and the problem-details errors are validated against the
 * response schema the spec declares for their operation, so a change to
 * either side turns red here.
 */
final class V3OpenApiConformanceTest extends TestCase
{
    private string $dbFile;

    public static function setUpBeforeClass(): void
    {
        self::assertFileExists(
            __DIR__ . '/../../../../docs/openapi-v3.yaml',
            'the conformance suite reads docs/openapi-v3.yaml relative to src/adapters/php/tests',
        );
    }

    protected function setUp(): void
    {
        $this->dbFile = (string) tempnam(sys_get_temp_dir(), 'ja_v3_openapi_');
        $pdo = new PDO('sqlite:' . $this->dbFile);
        $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
        $pdo->exec('CREATE TABLE users (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            age INTEGER
        )');
        $insert = $pdo->prepare('INSERT INTO users (name, age) VALUES (?, ?)');
        $insert->execute(['alice', 30]);
        $insert->execute(['bob', 40]);
        $insert->execute(['carol', 20]);
    }

    protected function tearDown(): void
    {
        if (is_file($this->dbFile)) {
            @unlink($this->dbFile);
        }
    }

    public function testReadResponseConformsToTheSpec(): void
    {
        [$status, $body] = $this->read(['name' => 'getUser', 'params' => '{"id":2}']);

        self::assertSame(200, $status);
        $this->assertConformsToOperation('get', 200, 'application/json', $body);
        $this->assertConformsToSchema('V3ReadSuccess', $body);
    }

    public function testPagedReadResponseConformsToTheSpec(): void
    {
        [$status, $body] = $this->read(['name' => 'listUsers', 'page' => '1', 'size' => '2']);

        self::assertSame(200, $status);
        $this->assertConformsToOperation('get', 200, 'application/json', $body);
        $this->assertConformsToSchema('V3PagedReadSuccess', $body);
    }

    public function testWriteResponseConformsToTheSpec(): void
    {
        [$status, $body] = $this->write('{"name":"insertUser","params":{"name":"dave","age":50}}');

        self::assertSame(200, $status);
        $this->assertConformsToOperation('post', 200, 'application/json', $body);
        $this->assertConformsToSchema('V3WriteSuccess', $body);
    }

    public function testBatchResponseConformsToTheSpec(): void
    {
        [$status, $body] = $this->write('{"batch":['
            . '{"name":"insertUser","params":{"name":"dave","age":50}},'
            . '{"name":"insertUser","params":{"name":"eve","age":51}}'
            . ']}');

        self::assertSame(200, $status);
        $this->assertConformsToOperation('post', 200, 'application/json', $body);
        $this->assertConformsToSchema('V3BatchSuccess', $body);
    }

    public function testBatchFailedErrorConformsToTheSpec(): void
    {
        [$status, $body] = $this->write('{"batch":['
            . '{"name":"insertUser","params":{"name":"dave","age":50}},'
            . '{"name":"insertUser","params":{"name":"eve","age":51},"expect":{"affected":9}}'
            . ']}');

        self::assertSame(409, $status);
        $this->assertConformsToResponse('409', $body, 'post');
        $this->assertConformsToSchema('V3ProblemDetails', $body);
        self::assertSame(1, $body['step']);
    }

    public function testUnknownQueryErrorConformsToTheSpec(): void
    {
        [$status, $body] = $this->read(['name' => 'missing']);

        self::assertSame(404, $status);
        $this->assertConformsToResponse('404', $body);
    }

    public function testBadRequestErrorConformsToTheSpec(): void
    {
        [$status, $body] = $this->read(['name' => 'getUser']);

        self::assertSame(400, $status);
        $this->assertConformsToResponse('400', $body);
        $this->assertConformsToSchema('V3ProblemDetails', $body);
    }

    public function testWrongMethodErrorConformsToTheSpec(): void
    {
        [$status, $body] = $this->write('{"name":"getUser","params":{"id":1}}');

        self::assertSame(405, $status);
        $this->assertConformsToResponse('405', $body);
    }

    public function testUnauthenticatedErrorConformsToTheSpec(): void
    {
        [$status, $body] = $this->read(['name' => 'listUsers'], ['auth' => ['hook' => static fn (): ?bool => null]]);

        self::assertSame(401, $status);
        $this->assertConformsToResponse('401', $body);
    }

    public function testForbiddenErrorConformsToTheSpec(): void
    {
        [$status, $body] = $this->write(
            '{"name":"insertUser","params":{"name":"dave","age":50}}',
            ['auth' => ['hook' => static fn (): bool => false]],
        );

        self::assertSame(403, $status);
        $this->assertConformsToResponse('403', $body, 'post');
    }

    public function testUnsupportedTypeErrorConformsToTheSpec(): void
    {
        [$status, $body] = ja_handle_query_v3($this->config(), 'POST', [], 'x', 'text/plain');

        self::assertSame(415, $status);
        $this->assertConformsToResponse('415', $body, 'post');
    }

    public function testUploadResponseConformsToTheSpec(): void
    {
        $dir = sys_get_temp_dir() . DIRECTORY_SEPARATOR . 'ja_v3_openapi_up_' . bin2hex(random_bytes(4));
        mkdir($dir, 0777, true);
        $tmp = (string) tempnam(sys_get_temp_dir(), 'ja_v3_openapi_file_');
        file_put_contents($tmp, "hello\n");
        try {
            $config = $this->config([
                'auth' => ['hook' => static fn (): bool => true],
                'uploads' => [
                    'folders' => ['doc' => ['dir' => $dir]],
                    'default_type' => 'document',
                    'types' => ['document' => ['extensions' => ['txt'], 'mime_types' => ['text/plain'], 'max_size' => 100]],
                ],
            ]);
            $files = ['file' => ['name' => 'notes.txt', 'tmp_name' => $tmp, 'error' => UPLOAD_ERR_OK, 'size' => 1]];
            [$status, $body] = ja_handle_upload_v3($config, $files, ['folder' => 'doc'], false);

            self::assertSame(201, $status);
            $schema = $this->resolvePointer('paths/~1upload/post/responses/201/content/application~1json/schema');
            $this->assertConformsTo($schema, $body, 'POST /upload 201 response');
            $this->assertConformsToSchema('V3UploadSuccess', $body);
        } finally {
            foreach (glob($dir . '/*') ?: [] as $stored) {
                @unlink($stored);
            }
            @rmdir($dir);
            @unlink($tmp);
        }
    }

    private function read(array $query, array $overrides = []): array
    {
        return ja_handle_query_v3($this->config($overrides), 'GET', $query);
    }

    private function write(string $body, array $overrides = []): array
    {
        return ja_handle_query_v3(
            $this->config(array_replace_recursive(['auth' => ['hook' => static fn (): bool => true]], $overrides)),
            'POST',
            [],
            $body,
            'application/json',
        );
    }

    private function assertConformsToOperation(string $method, int $status, string $mediaType, array $body): void
    {
        $schema = $this->resolvePointer(sprintf(
            'paths/~1json_adapter/%s/responses/%d/content/%s/schema',
            $method,
            $status,
            str_replace('/', '~1', $mediaType),
        ));
        $this->assertConformsTo($schema, $body, sprintf('/json_adapter %s %d response', strtoupper($method), $status));
    }

    /**
     * Error responses are $refs to components/responses/*; resolves the ref
     * and validates against its problem+json schema.
     */
    private function assertConformsToResponse(string $status, array $body, string $method = 'get'): void
    {
        $response = $this->resolvePointer('paths/~1json_adapter/' . $method . '/responses/' . $status);
        $response = $this->resolveRefs($response);
        $schema = $response['content']['application/problem+json']['schema'] ?? null;
        self::assertIsArray($schema, "no problem+json schema for status $status");
        $this->assertConformsTo($schema, $body, "status $status problem details");
    }

    private function assertConformsToSchema(string $name, array $body): void
    {
        $schema = $this->resolvePointer('components/schemas/' . $name);
        $this->assertConformsTo($schema, $body, $name);
    }

    private function assertConformsTo(array $schema, array $body, string $what): void
    {
        $validator = new Validator();
        $data = json_decode(json_encode($body), false, 512, JSON_THROW_ON_ERROR);
        $schemaObject = json_decode(json_encode($this->resolveRefs($schema)), false, 512, JSON_THROW_ON_ERROR);
        $validator->validate($data, $schemaObject);

        self::assertTrue(
            $validator->isValid(),
            $what . " does not conform to docs/openapi-v3.yaml:\n" . implode("\n", array_map(
                static fn (array $error): string => sprintf('- [%s] %s', $error['property'] ?: '/', $error['message']),
                $validator->getErrors(),
            )),
        );
    }

    private function resolveRefs(array $node): array
    {
        $resolved = [];
        foreach ($node as $key => $value) {
            if ($key === '$ref' && is_string($value) && str_starts_with($value, '#/')) {
                return $this->resolveRefs($this->resolvePointer(substr($value, 2)));
            }
            $resolved[$key] = is_array($value) ? $this->resolveRefs($value) : $value;
        }
        return $resolved;
    }

    private function resolvePointer(string $pointer): array
    {
        $node = self::spec();
        foreach (explode('/', $pointer) as $segment) {
            $segment = str_replace(['~1', '~0'], ['/', '~'], $segment);
            if (is_array($node) && array_key_exists($segment, $node)) {
                $node = $node[$segment];
                continue;
            }
            self::fail('docs/openapi-v3.yaml has no #/' . $pointer . ' for the conformance suite');
        }
        return $node;
    }

    private static function spec(): array
    {
        static $spec = null;
        if ($spec === null) {
            $spec = Yaml::parseFile(__DIR__ . '/../../../../docs/openapi-v3.yaml');
            self::assertIsArray($spec);
        }
        return $spec;
    }

    private function config(array $overrides = []): array
    {
        $config = [
            'debug' => false,
            'log' => null,
            'auth' => ['hook' => null],
            'paging' => ['default_size' => 2, 'max_size' => 3],
            'hosts' => ['main' => ['dsn' => 'sqlite:' . $this->dbFile]],
            'v3' => [
                'queries' => [
                    'getUser' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name, age FROM users WHERE id = :id',
                        'params' => ['id'],
                    ],
                    'listUsers' => [
                        'kind' => 'read',
                        'connection' => 'main',
                        'sql' => 'SELECT id, name, age FROM users WHERE {filters} ORDER BY id',
                        'params' => [],
                        'filters' => ['id', 'name', 'age'],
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

        return array_replace_recursive($config, $overrides);
    }
}
