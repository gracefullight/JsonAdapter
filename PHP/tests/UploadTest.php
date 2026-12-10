<?php

declare(strict_types=1);

use PHPUnit\Framework\TestCase;

/**
 * Covers the upload contract in docs/backend-contract.md: the server-owned
 * policy (extensions, content-detected MIME types, real size, dimensions,
 * configured folders), server-generated names and the auth hook.
 */
final class UploadTest extends TestCase
{
    private string $uploadDir;

    /** @var list<string> */
    private array $tempFiles = [];

    protected function setUp(): void
    {
        $this->uploadDir = sys_get_temp_dir() . DIRECTORY_SEPARATOR . 'ja_uploads_' . bin2hex(random_bytes(4));
        mkdir($this->uploadDir, 0777, true);
    }

    protected function tearDown(): void
    {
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
            'uploads' => [
                'folders' => [
                    'doc' => ['dir' => $this->uploadDir, 'url' => '/storage/doc'],
                ],
                'default_type' => 'document',
                'types' => [
                    'image' => [
                        'extensions' => ['png'],
                        'mime_types' => ['image/png'],
                        'max_size' => 1000,
                        'max_width' => 2,
                        'max_height' => 2,
                    ],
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
     * Builds a $_FILES-style entry with a real temp file behind it. The
     * declared type/size fields deliberately hold wrong values: the adapter
     * must ignore them.
     *
     * @return array<string, array<string, mixed>>
     */
    private function tempFile(string $name, string $content): array
    {
        $tmp = (string) tempnam(sys_get_temp_dir(), 'ja_up_');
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

    /**
     * Builds a truecolor PNG of the given size in pure PHP: the PNG CRC-32
     * is the same algorithm as hash('crc32b').
     */
    private function makePng(int $width, int $height): string
    {
        $raw = '';
        for ($y = 0; $y < $height; $y++) {
            $raw .= "\x00" . str_repeat("\xff\x00\x00", $width);
        }
        $ihdr = pack('N2C5', $width, $height, 8, 2, 0, 0, 0);

        return "\x89PNG\r\n\x1a\n"
            . $this->pngChunk('IHDR', $ihdr)
            . $this->pngChunk('IDAT', (string) gzcompress($raw))
            . $this->pngChunk('IEND', '');
    }

    private function pngChunk(string $type, string $data): string
    {
        return pack('N', strlen($data)) . $type . $data . hash('crc32b', $type . $data, true);
    }

    /**
     * @return array{0: int, 1: array}
     */
    private function upload(array $config, array $files, array $post): array
    {
        return ja_handle_upload($config, $files, $post, false);
    }

    public function testAcceptedUploadStoresAServerGeneratedName(): void
    {
        [$status, $body] = $this->upload(
            $this->config(),
            $this->tempFile('holiday.png', $this->makePng(1, 1)),
            ['folder' => 'doc', 'type' => 'image'],
        );
        self::assertSame(1, $body['code']);
        self::assertMatchesRegularExpression('/^[0-9a-f]{32}\.png$/', $body['data']['file']);
        self::assertSame('doc', $body['data']['folder']);
        self::assertSame('/storage/doc/' . $body['data']['file'], $body['data']['url']);
        self::assertFileExists($this->uploadDir . DIRECTORY_SEPARATOR . $body['data']['file']);
    }

    public function testBadExtensionIsRefused(): void
    {
        [$status, $body] = $this->upload(
            $this->config(),
            $this->tempFile('shell.php', '<?php echo 1;'),
            ['folder' => 'doc', 'type' => 'image'],
        );
        self::assertSame(0, $body['code']);
        self::assertSame('upload refused', $body['message']);
        self::assertSame([], glob($this->uploadDir . '/*') ?: []);
    }

    public function testSpoofedMimeIsRefused(): void
    {
        // text content named .png: the extension is allowed, the detected
        // content type is not
        [$status, $body] = $this->upload(
            $this->config(),
            $this->tempFile('notes.png', 'hello world'),
            ['folder' => 'doc', 'type' => 'image'],
        );
        self::assertSame(0, $body['code']);
        self::assertSame('upload refused', $body['message']);
        self::assertSame([], glob($this->uploadDir . '/*') ?: []);
    }

    public function testUnknownFolderIsRefused(): void
    {
        [$status, $body] = $this->upload(
            $this->config(),
            $this->tempFile('a.png', $this->makePng(1, 1)),
            ['folder' => '../../etc', 'type' => 'image'],
        );
        self::assertSame(0, $body['code']);
        self::assertSame('upload refused', $body['message']);
        self::assertSame([], glob($this->uploadDir . '/*') ?: []);
    }

    public function testOversizeFileIsRefused(): void
    {
        // the client claims 1 byte; the server measures the real file
        [$status, $body] = $this->upload(
            $this->config(),
            $this->tempFile('big.txt', str_repeat('A', 200)),
            ['folder' => 'doc', 'type' => 'document'],
        );
        self::assertSame(0, $body['code']);
        self::assertSame('upload refused', $body['message']);
        self::assertSame([], glob($this->uploadDir . '/*') ?: []);
    }

    public function testOversizeImageDimensionsAreRefused(): void
    {
        $config = $this->config([
            'uploads' => ['types' => ['image' => ['max_width' => 1, 'max_height' => 1]]],
        ]);
        [$status, $body] = $this->upload(
            $config,
            $this->tempFile('wide.png', $this->makePng(2, 2)),
            ['folder' => 'doc', 'type' => 'image'],
        );
        self::assertSame(0, $body['code']);
        self::assertSame('upload refused', $body['message']);
        self::assertSame([], glob($this->uploadDir . '/*') ?: []);
    }

    public function testImageTypeRefusesNonImageContent(): void
    {
        // the image group has dimension limits, so the file must decode
        [$status, $body] = $this->upload(
            $this->config(),
            $this->tempFile('fake.png', str_repeat("\x89PNG", 10)),
            ['folder' => 'doc', 'type' => 'image'],
        );
        self::assertSame(0, $body['code']);
        self::assertSame('upload refused', $body['message']);
    }

    public function testUploadIsRefusedWithoutAuthHook(): void
    {
        $config = $this->config(['auth' => ['hook' => null]]);
        [$status, $body] = $this->upload(
            $config,
            $this->tempFile('a.png', $this->makePng(1, 1)),
            ['folder' => 'doc', 'type' => 'image'],
        );
        self::assertSame(0, $body['code']);
        self::assertSame('unauthorized', $body['message']);
        self::assertSame([], glob($this->uploadDir . '/*') ?: []);
    }

    public function testUploadIsRefusedWhenTheHookDenies(): void
    {
        $config = $this->config(['auth' => ['hook' => static fn (): bool => false]]);
        [$status, $body] = $this->upload(
            $config,
            $this->tempFile('a.png', $this->makePng(1, 1)),
            ['folder' => 'doc', 'type' => 'image'],
        );
        self::assertSame(0, $body['code']);
        self::assertSame('unauthorized', $body['message']);
    }

    public function testMissingFileFieldIsRefused(): void
    {
        [$status, $body] = $this->upload($this->config(), [], ['folder' => 'doc']);
        self::assertSame(0, $body['code']);
        self::assertSame('upload refused', $body['message']);
    }

    public function testUnknownTypeIsRefused(): void
    {
        [$status, $body] = $this->upload(
            $this->config(),
            $this->tempFile('a.png', $this->makePng(1, 1)),
            ['folder' => 'doc', 'type' => 'movie'],
        );
        self::assertSame(0, $body['code']);
        self::assertSame('upload refused', $body['message']);
    }

    public function testMissingTypeFallsBackToTheConfiguredDefault(): void
    {
        [$status, $body] = $this->upload(
            $this->config(),
            $this->tempFile('notes.txt', "hello\n"),
            ['folder' => 'doc'],
        );
        self::assertSame(1, $body['code']);
        self::assertMatchesRegularExpression('/^[0-9a-f]{32}\.txt$/', $body['data']['file']);
    }

    public function testErrorShapeIsConsistent(): void
    {
        [$status, $body] = $this->upload($this->config(), [], ['folder' => 'doc']);
        self::assertSame(200, $status);
        self::assertSame(['code', 'message'], array_keys($body));
        self::assertSame(0, $body['code']);
        self::assertSame('upload refused', $body['message']);
    }
}
