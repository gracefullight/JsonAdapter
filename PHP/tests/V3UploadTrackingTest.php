<?php

declare(strict_types=1);

use PHPUnit\Framework\TestCase;

/**
 * Upload tracking and claiming (contract B.9): the tracking row insert, the
 * claim inside the write transaction, the unclaimed sweep and the
 * configuration check rules. The shared cases live in
 * conformance/cases/89-97.json and run in V3ConformanceTest; these tests
 * pin the PHP-specific edges (a failed recording deletes the file, a sweep
 * failure never fails the upload, path resolution).
 */
final class V3UploadTrackingTest extends TestCase
{
    private string $dbFile;

    private string $uploadDir;

    /** @var list<string> */
    private array $tempFiles = [];

    protected function setUp(): void
    {
        $this->dbFile = (string) tempnam(sys_get_temp_dir(), 'ja_track_db_');
        $pdo = new PDO('sqlite:' . $this->dbFile);
        $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
        $pdo->exec('CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, age INTEGER, status TEXT)');
        $pdo->exec('CREATE TABLE ja_idempotency_keys (idempotency_key TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, response_body TEXT NULL, created_at TEXT NOT NULL)');
        $pdo->exec('CREATE TABLE ja_uploads (path TEXT PRIMARY KEY, claimed INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL)');
        $insert = $pdo->prepare('INSERT INTO users (name, age, status) VALUES (?, ?, ?)');
        $insert->execute(['alice', 30, 'active']);
        $insert->execute(['bob', 40, 'active']);

        $this->uploadDir = sys_get_temp_dir() . DIRECTORY_SEPARATOR . 'ja_track_up_' . bin2hex(random_bytes(4));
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

    private function config(array $overrides = []): array
    {
        $config = [
            'debug' => false,
            'log' => null,
            'auth' => ['hook' => static fn (): bool => true],
            'hosts' => [
                'main' => [
                    'dsn' => 'sqlite:' . $this->dbFile,
                    'idempotency_table' => 'ja_idempotency_keys',
                ],
            ],
            'v3' => [
                'queries' => [
                    'insertUser' => [
                        'kind' => 'write',
                        'connection' => 'main',
                        'sql' => 'INSERT INTO users (name, age, status) VALUES (:name, :age, :status)',
                        'params' => ['name', 'age', 'status'],
                    ],
                    'renameUser' => [
                        'kind' => 'write',
                        'connection' => 'main',
                        'sql' => 'UPDATE users SET name = :name WHERE id = :id',
                        'params' => ['name', 'id'],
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
                        'max_size' => 1000,
                    ],
                ],
            ],
        ];

        return array_replace_recursive($config, $overrides);
    }

    private function trackedConfig(): array
    {
        return $this->config([
            'uploads' => [
                'tracking' => ['connection' => 'main', 'table' => 'ja_uploads', 'ttl_hours' => 24],
            ],
        ]);
    }

    /** @return array<string, array<string, mixed>> */
    private function tempFile(string $name, string $content): array
    {
        $tmp = (string) tempnam(sys_get_temp_dir(), 'ja_track_up_');
        file_put_contents($tmp, $content);
        $this->tempFiles[] = $tmp;

        return [
            'file' => [
                'name' => $name,
                'type' => 'application/octet-stream',
                'tmp_name' => $tmp,
                'error' => UPLOAD_ERR_OK,
                'size' => 1,
            ],
        ];
    }

    private function seedUploadRow(string $path, int $claimed = 0, ?string $createdAt = null): void
    {
        $pdo = new PDO('sqlite:' . $this->dbFile);
        $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
        $statement = $pdo->prepare('INSERT INTO ja_uploads (path, claimed, created_at) VALUES (?, ?, ?)');
        $statement->execute([$path, $claimed, $createdAt ?? gmdate('Y-m-d H:i:s')]);
    }

    public function testTrackedUploadInsertsRowAndAnswersPath(): void
    {
        [$status, $body] = ja_handle_upload_v3(
            $this->trackedConfig(),
            $this->tempFile('note.txt', 'hello'),
            ['folder' => 'doc', 'type' => 'document'],
            false,
        );

        self::assertSame(201, $status);
        self::assertArrayHasKey('path', $body);
        self::assertSame('doc/' . $body['file'], $body['path']);
        self::assertFileExists($this->uploadDir . DIRECTORY_SEPARATOR . $body['file']);

        $pdo = new PDO('sqlite:' . $this->dbFile);
        $row = $pdo->query("SELECT path, claimed FROM ja_uploads WHERE path = " . $pdo->quote($body['path']))->fetch(PDO::FETCH_ASSOC);
        self::assertIsArray($row);
        self::assertSame(0, (int) $row['claimed']);
    }

    public function testUntrackedUploadHasNoPathField(): void
    {
        [$status, $body] = ja_handle_upload_v3(
            $this->config(),
            $this->tempFile('note.txt', 'hello'),
            ['folder' => 'doc', 'type' => 'document'],
            false,
        );

        self::assertSame(201, $status);
        self::assertArrayNotHasKey('path', $body);
    }

    public function testFailedRecordingDeletesTheStoredFileAndAnswers500(): void
    {
        // The tracking table is missing: the insert fails, so the stored
        // file is deleted and the upload answers 500 (contract B.9).
        $pdo = new PDO('sqlite:' . $this->dbFile);
        $pdo->exec('DROP TABLE ja_uploads');

        [$status, $body] = ja_handle_upload_v3(
            $this->trackedConfig(),
            $this->tempFile('note.txt', 'hello'),
            ['folder' => 'doc', 'type' => 'document'],
            false,
        );

        self::assertSame(500, $status);
        self::assertSame('server_error', $body['code']);
        self::assertSame([], glob($this->uploadDir . '/*.txt') ?: []);
    }

    public function testWriteClaimsUploadsInItsTransaction(): void
    {
        $this->seedUploadRow('doc/seeded.txt');
        $config = $this->trackedConfig();
        $raw = json_encode([
            'name' => 'insertUser',
            'params' => ['name' => 'eve', 'age' => 22, 'status' => 'active'],
            'uploads' => ['doc/seeded.txt'],
        ]);

        [$status, $body] = ja_handle_query_v3($config, 'POST', [], $raw, 'application/json');

        self::assertSame(200, $status);
        self::assertSame(1, $body['affected']);
        $pdo = new PDO('sqlite:' . $this->dbFile);
        self::assertSame(1, (int) $pdo->query("SELECT claimed FROM ja_uploads WHERE path = 'doc/seeded.txt'")->fetchColumn());
    }

    public function testUnknownUploadPathRollsBackTheWrite(): void
    {
        $config = $this->trackedConfig();
        $raw = json_encode([
            'name' => 'insertUser',
            'params' => ['name' => 'eve', 'age' => 22, 'status' => 'active'],
            'uploads' => ['doc/ghost.txt'],
        ]);

        [$status, $body] = ja_handle_query_v3($config, 'POST', [], $raw, 'application/json');

        self::assertSame(409, $status);
        self::assertSame('upload_unclaimed', $body['code']);
        self::assertSame('Upload not claimable', $body['title']);
        $pdo = new PDO('sqlite:' . $this->dbFile);
        self::assertSame(2, (int) $pdo->query('SELECT COUNT(*) FROM users')->fetchColumn());
    }

    public function testUploadsWithoutTrackingIs400(): void
    {
        $raw = json_encode([
            'name' => 'insertUser',
            'params' => ['name' => 'eve', 'age' => 22, 'status' => 'active'],
            'uploads' => ['doc/seeded.txt'],
        ]);

        [$status, $body] = ja_handle_query_v3($this->config(), 'POST', [], $raw, 'application/json');

        self::assertSame(400, $status);
        self::assertSame('bad_request', $body['code']);
    }

    public function testMalformedUploadsShapesAre400(): void
    {
        $config = $this->trackedConfig();
        foreach ([[], [''], [42], 'doc/seeded.txt', array_fill(0, 51, 'doc/x.txt')] as $uploads) {
            $raw = json_encode([
                'name' => 'insertUser',
                'params' => ['name' => 'eve', 'age' => 22, 'status' => 'active'],
                'uploads' => $uploads,
            ]);
            [$status] = ja_handle_query_v3($config, 'POST', [], $raw, 'application/json');
            self::assertSame(400, $status, json_encode($uploads));
        }
    }

    public function testSweepRemovesOldUnclaimedButNotClaimedOrFresh(): void
    {
        $this->seedUploadRow('doc/old-unclaimed.txt', 0, '2020-01-01 00:00:00');
        $this->seedUploadRow('doc/old-claimed.txt', 1, '2020-01-01 00:00:00');
        $this->seedUploadRow('doc/fresh.txt', 0);
        foreach (['old-unclaimed.txt', 'old-claimed.txt', 'fresh.txt'] as $name) {
            file_put_contents($this->uploadDir . DIRECTORY_SEPARATOR . $name, 'x');
        }

        [$status] = ja_handle_upload_v3(
            $this->trackedConfig(),
            $this->tempFile('trigger.txt', 'hello'),
            ['folder' => 'doc', 'type' => 'document'],
            false,
        );

        self::assertSame(201, $status);
        self::assertFileDoesNotExist($this->uploadDir . DIRECTORY_SEPARATOR . 'old-unclaimed.txt');
        self::assertFileExists($this->uploadDir . DIRECTORY_SEPARATOR . 'old-claimed.txt');
        self::assertFileExists($this->uploadDir . DIRECTORY_SEPARATOR . 'fresh.txt');
        $pdo = new PDO('sqlite:' . $this->dbFile);
        self::assertSame(0, (int) $pdo->query("SELECT COUNT(*) FROM ja_uploads WHERE path = 'doc/old-unclaimed.txt'")->fetchColumn());
        self::assertSame(1, (int) $pdo->query("SELECT COUNT(*) FROM ja_uploads WHERE path = 'doc/old-claimed.txt'")->fetchColumn());
    }

    public function testSweepSkipsPathsOutsideTheUploadFolders(): void
    {
        $this->seedUploadRow('../outside.txt', 0, '2020-01-01 00:00:00');
        $this->seedUploadRow('doc/../escape.txt', 0, '2020-01-01 00:00:00');
        $outside = dirname($this->uploadDir) . DIRECTORY_SEPARATOR . 'outside.txt';
        if (is_file($outside)) {
            @unlink($outside);
        }

        [$status] = ja_handle_upload_v3(
            $this->trackedConfig(),
            $this->tempFile('trigger.txt', 'hello'),
            ['folder' => 'doc', 'type' => 'document'],
            false,
        );

        self::assertSame(201, $status);
        // Both seeded rows stay (skipped, never followed); the triggering
        // upload's own fresh row is the third unclaimed row.
        $pdo = new PDO('sqlite:' . $this->dbFile);
        self::assertSame(3, (int) $pdo->query('SELECT COUNT(*) FROM ja_uploads WHERE claimed = 0')->fetchColumn());
    }

    public function testConfigCheckReportsTrackingProblems(): void
    {
        $badTable = $this->trackedConfig();
        $badTable['uploads']['tracking']['table'] = 'ja uploads; DROP TABLE users';
        $badTtl = $this->trackedConfig();
        $badTtl['uploads']['tracking']['ttl_hours'] = 0;
        $badConnection = $this->trackedConfig();
        $badConnection['uploads']['tracking']['connection'] = 'missing';

        foreach ([$badTable, $badTtl, $badConnection] as $config) {
            self::assertNotSame([], ja_v3_check_config($config));
        }
        self::assertSame([], ja_v3_check_config($this->trackedConfig()));
    }
}
