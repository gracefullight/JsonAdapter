<?php

declare(strict_types=1);

use JsonSchema\Constraints\Constraint;
use JsonSchema\Validator;
use PHPUnit\Framework\TestCase;
use Symfony\Component\Yaml\Yaml;

/**
 * Pins the adapter's real responses to docs/openapi.yaml: the OpenAPI
 * description and the implementation must not drift apart. Every response the
 * adapter actually produces — a plain read, a paged read, a write, a refusal
 * and an upload result — is validated against the response schema the spec
 * declares for its operation, so a change to either side turns red here.
 */
final class OpenApiConformanceTest extends TestCase
{
    private string $dbFile;

    private string $uploadDir;

    /** @var list<string> */
    private array $tempFiles = [];

    public static function setUpBeforeClass(): void
    {
        self::assertFileExists(
            __DIR__ . '/../../docs/openapi.yaml',
            'the conformance suite reads docs/openapi.yaml relative to PHP/tests',
        );
    }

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

        $this->uploadDir = sys_get_temp_dir() . DIRECTORY_SEPARATOR . 'ja_openapi_' . bin2hex(random_bytes(4));
        mkdir($this->uploadDir, 0777, true);
    }

    protected function tearDown(): void
    {
        if (is_file($this->dbFile)) {
            @unlink($this->dbFile);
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

    public function testPlainReadResponseConformsToTheSpec(): void
    {
        [$status, $body] = ja_handle_query($this->config(), 'GET', [
            'ja_host' => 'main',
            'ja_type' => 'getDBFunc',
            'ja_name' => 'getUser',
            'ja_param' => [2],
        ]);

        self::assertSame(200, $status);
        $this->assertConformsToOperation('/json_adapter', 'get', 200, $body);
        $this->assertConformsToSchema('ReadSuccess', $body);
    }

    public function testPagedReadResponseConformsToTheSpec(): void
    {
        [$status, $body] = ja_handle_query($this->config(), 'GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'listUsers',
            'ja_paging' => ['page' => '1', 'size' => '2'],
        ]);

        self::assertSame(200, $status);
        $this->assertConformsToOperation('/json_adapter', 'get', 200, $body);
        $this->assertConformsToSchema('PagedReadSuccess', $body);
    }

    public function testWriteResponseConformsToTheSpec(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => true]]);
        [$status, $body] = ja_handle_query($config, 'POST', [
            'ja_type' => 'setDBFunc',
            'ja_name' => 'insertUser',
            'ja_param' => ['eve', 99],
        ]);

        self::assertSame(200, $status);
        $this->assertConformsToOperation('/json_adapter', 'post', 200, $body);
        $this->assertConformsToSchema('WriteSuccess', $body);
    }

    public function testRefusalResponseConformsToTheSpec(): void
    {
        [$status, $body] = ja_handle_query($this->config(), 'GET', [
            'ja_type' => 'getDBFunc',
            'ja_name' => 'nope',
        ]);

        self::assertSame(200, $status);
        $this->assertConformsToOperation('/json_adapter', 'get', 200, $body);
        $this->assertConformsToSchema('Error', $body);
    }

    public function testUploadResponseConformsToTheSpec(): void
    {
        [$status, $body] = $this->upload('notes.txt', "hello\n", ['folder' => 'doc']);

        self::assertSame(200, $status);
        $this->assertConformsToOperation('/upload', 'post', 200, $body);
        $this->assertConformsToSchema('UploadSuccess', $body);
    }

    /**
     * The spec's 200 response for an operation is a oneOf over its possible
     * bodies; a real response must match exactly one alternative.
     */
    private function assertConformsToOperation(string $path, string $method, int $status, array $body): void
    {
        $schema = $this->resolvePointer(
            sprintf(
                'paths/%s/%s/responses/%d/content/application~1json/schema',
                str_replace('/', '~1', $path),
                $method,
                $status,
            ),
        );
        $this->assertConformsTo($schema, $body, sprintf('%s %s %d response', $path, strtoupper($method), $status));
    }

    private function assertConformsToSchema(string $name, array $body): void
    {
        $schema = $this->resolvePointer('components/schemas/' . $name);
        $this->assertConformsTo($schema, $body, $name);
    }

    private function assertConformsTo(array $schema, array $body, string $what): void
    {
        $validator = new Validator();
        $validator->validate(
            json_decode(json_encode($body), false, 512, JSON_THROW_ON_ERROR),
            json_decode(json_encode($this->resolveRefs($schema)), false, 512, JSON_THROW_ON_ERROR),
            Constraint::CHECK_MODE_VALIDATE_ONLY,
        );

        self::assertTrue(
            $validator->isValid(),
            $what . " does not conform to docs/openapi.yaml:\n" . implode("\n", array_map(
                static fn (array $error): string => sprintf('- [%s] %s', $error['property'] ?: '/', $error['message']),
                $validator->getErrors(),
            )),
        );
    }

    /**
     * The spec keeps its schemas under #/components/schemas; the validator sees
     * the extracted schema on its own, so references are resolved in here.
     */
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
            self::fail('docs/openapi.yaml has no #/' . $pointer . ' for the conformance suite');
        }
        return $node;
    }

    private static function spec(): array
    {
        static $spec = null;
        if ($spec === null) {
            $spec = Yaml::parseFile(__DIR__ . '/../../docs/openapi.yaml');
            self::assertIsArray($spec);
        }
        return $spec;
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
    private function upload(string $name, string $content, array $post): array
    {
        $tmp = (string) tempnam(sys_get_temp_dir(), 'ja_openapi_file_');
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

        return ja_handle_upload($this->config(['auth' => ['hook' => static fn (): bool => true]]), $files, $post, false);
    }
}
