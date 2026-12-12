<?php

declare(strict_types=1);

require_once __DIR__ . '/http.php';
require_once __DIR__ . '/query_v3.php';

/**
 * The upload endpoint's policy. Every rule comes from server configuration;
 * the client's type, size, folder, file name and declared MIME type are
 * never trusted. The contract is specified in docs/backend-contract.md
 * (repository root).
 */

/**
 * Entry point for upload.php and the tests: returns
 * array{0: int, 1: array} — an HTTP status and a response body.
 * $realUpload moves the file with move_uploaded_file(); the tests pass
 * false to store regular files instead of real PHP uploads.
 */
function ja_handle_upload(array $config, array $files, array $post, bool $realUpload = true): array
{
    try {
        return ja_run_upload($config, $files, $post, $realUpload);
    } catch (JaError $e) {
        ja_log($config, 'upload refused: ' . $e->clientMessage, $e->logDetail);
        return [$e->status, ja_error_response($config, $e->clientMessage, $e->logDetail)];
    } catch (Throwable $e) {
        $detail = get_class($e) . ': ' . $e->getMessage();
        ja_log($config, 'upload failed', $detail);
        return [500, ja_error_response($config, 'server error', $detail)];
    }
}

/**
 * v3 upload entry point: the same server-side policy and stored result, but
 * the three-value auth result, HTTP 201 on success and RFC 9457 errors.
 *
 * @return array{0: int, 1: array, 2?: string}
 */
function ja_handle_upload_v3(array $config, array $files, array $post, bool $realUpload = true, ?string $idempotencyKey = null, ?string $requestIdHeader = null): array
{
    // The request id (contract B.8): resolved once, before anything runs,
    // and carried by every response header and log line of this request.
    ja_set_request_id(ja_resolve_request_id($requestIdHeader));
    try {
        // Idempotency is supported for writes and batches only (contract
        // B.2.4): an upload carrying the header is refused before auth runs.
        if ($idempotencyKey !== null) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'Idempotency-Key is not supported for uploads');
        }
        ja_v3_authorize($config, 'upload', null);
        $data = ja_store_upload($config, $files, $post, $realUpload);
        // Upload tracking (contract B.9): a tracked upload records its row
        // before answering, so a file never exists without its row. A sweep
        // failure is logged and never fails the upload.
        $tracking = ja_v3_upload_tracking($config);
        if ($tracking !== null) {
            ja_v3_record_upload($config, $tracking, $data, $post);
            ja_v3_sweep_uploads($config, $tracking);
        }
        return ja_v3_with_request_id([201, $data]);
    } catch (JaV3Problem $e) {
        ja_log($config, 'v3 upload refused: ' . $e->errorCode, $e->getMessage());
        return ja_v3_with_request_id([$e->status, ja_v3_error_body($config, $e->title, $e->status, $e->errorCode, $e->getMessage()), 'application/problem+json; charset=utf-8']);
    } catch (JaError $e) {
        ja_log($config, 'v3 upload refused: ' . $e->clientMessage, $e->logDetail);
        [$status, $code, $title] = ja_v3_upload_error($e);
        return ja_v3_with_request_id([$status, ja_v3_error_body($config, $title, $status, $code, $e->logDetail), 'application/problem+json; charset=utf-8']);
    } catch (Throwable $e) {
        $detail = get_class($e) . ': ' . $e->getMessage();
        ja_log($config, 'v3 upload failed', $detail);
        $body = ja_v3_error_body($config, 'Server error', 500, 'server_error', $detail);
        return ja_v3_with_request_id([500, $body, 'application/problem+json; charset=utf-8']);
    } finally {
        ja_clear_request_id();
    }
}

/**
 * Maps the shared upload policy's refusals onto the v3 error table from the
 * explicit problem code the policy attached: an oversize file or image is
 * 413 too_large, a disallowed type/extension/MIME or a file that fails
 * sniffing is 415 unsupported_type, anything else is 400. The log message
 * text is never parsed.
 *
 * @return array{0: int, 1: string, 2: string}
 */
function ja_v3_upload_error(JaError $e): array
{
    if ($e->status >= 500) {
        return [500, 'server_error', 'Server error'];
    }
    $status = $e->problemStatus ?? 400;
    return match ($e->problemCode) {
        'too_large' => [413, 'too_large', 'Upload too large'],
        'unsupported_type' => [415, 'unsupported_type', 'Unsupported type'],
        default => [$status, 'bad_request', 'Bad request'],
    };
}

function ja_run_upload(array $config, array $files, array $post, bool $realUpload): array
{
    // Uploads are writes: no configured auth hook, no upload.
    if (!ja_auth_configured($config)) {
        throw new JaError('unauthorized', 'auth hook is not configured; uploads are refused');
    }
    if (!ja_call_auth_hook($config, 'POST', true)) {
        throw new JaError('unauthorized', 'auth hook denied the upload');
    }

    return [200, ['code' => 1, 'data' => ja_store_upload($config, $files, $post, $realUpload)]];
}

/**
 * Validates and stores one upload: folder map, type rules, real size,
 * content-detected MIME type, dimensions, server-generated name. Returns
 * the v3 success body; refusals are JaError with the v2 wording.
 */
function ja_store_upload(array $config, array $files, array $post, bool $realUpload): array
{
    $file = $files['file'] ?? null;
    if (!is_array($file) || !is_string($file['tmp_name'] ?? null)) {
        throw new JaError('upload refused', 'file field missing');
    }
    if (($file['error'] ?? UPLOAD_ERR_NO_FILE) !== UPLOAD_ERR_OK) {
        throw new JaError('upload refused', 'upload error code ' . var_export($file['error'] ?? null, true));
    }
    if (!is_file($file['tmp_name'])) {
        throw new JaError('upload refused', 'uploaded file is missing');
    }

    $uploads = is_array($config['uploads'] ?? null) ? $config['uploads'] : [];

    // folder: a configured name mapped to a server directory. The client
    // string is never used as a path.
    $folderName = $post['folder'] ?? '';
    if (!is_string($folderName) || $folderName === '') {
        throw new JaError('upload refused', 'folder missing');
    }
    $folders = is_array($uploads['folders'] ?? null) ? $uploads['folders'] : [];
    $folder = $folders[$folderName] ?? null;
    if (!is_array($folder) || !is_string($folder['dir'] ?? null) || $folder['dir'] === '') {
        throw new JaError('upload refused', "folder $folderName is not configured");
    }
    if (!is_dir($folder['dir'])) {
        throw new JaError('upload refused', 'folder directory missing on disk: ' . $folder['dir']);
    }

    // type: a configured rule group, or the configured default.
    $typeName = $post['type'] ?? null;
    if (!is_string($typeName) || $typeName === '') {
        $typeName = $uploads['default_type'] ?? null;
    }
    $types = is_array($uploads['types'] ?? null) ? $uploads['types'] : [];
    $type = is_string($typeName) ? ($types[$typeName] ?? null) : null;
    if (!is_array($type)) {
        throw new JaError('upload refused', 'upload type is not configured: ' . var_export($typeName, true), 200, 'unsupported_type', 415);
    }

    // Real size from the received file, not the client's claim.
    $size = (int) filesize($file['tmp_name']);
    $maxSize = (int) ($type['max_size'] ?? 0);
    if ($maxSize > 0 && $size > $maxSize) {
        throw new JaError('upload refused', "file is $size bytes, max $maxSize", 200, 'too_large', 413);
    }

    // Extension from the original name, checked against the allowed list.
    $originalName = is_string($file['name'] ?? null) ? $file['name'] : '';
    $extension = strtolower(pathinfo($originalName, PATHINFO_EXTENSION));
    $allowedExtensions = is_array($type['extensions'] ?? null) ? $type['extensions'] : [];
    if ($extension === '' || !in_array($extension, $allowedExtensions, true)) {
        throw new JaError('upload refused', "extension $extension not allowed", 200, 'unsupported_type', 415);
    }

    // MIME type determined from the content, never from the client.
    $finfo = finfo_open(FILEINFO_MIME_TYPE);
    if ($finfo === false) {
        throw new JaError('server error', 'fileinfo extension unavailable', 500);
    }
    $mime = finfo_file($finfo, $file['tmp_name']);
    finfo_close($finfo);
    $allowedMimes = is_array($type['mime_types'] ?? null) ? $type['mime_types'] : [];
    if (!is_string($mime) || $mime === '' || !in_array($mime, $allowedMimes, true)) {
        throw new JaError('upload refused', "mime type " . var_export($mime, true) . " not allowed", 200, 'unsupported_type', 415);
    }

    // Types with dimension limits must decode as images, within the limits.
    if (isset($type['max_width']) || isset($type['max_height']) || str_starts_with($mime, 'image/')) {
        $imageInfo = @getimagesize($file['tmp_name']);
        if ($imageInfo === false) {
            throw new JaError('upload refused', 'file does not decode as an image', 200, 'unsupported_type', 415);
        }
        [$width, $height] = $imageInfo;
        $maxWidth = (int) ($type['max_width'] ?? 0);
        $maxHeight = (int) ($type['max_height'] ?? 0);
        if (($maxWidth > 0 && $width > $maxWidth) || ($maxHeight > 0 && $height > $maxHeight)) {
            // The contract maps an over-limit image to 413 too_large, like a file.
            throw new JaError('upload refused', "image is {$width}x{$height}, max {$maxWidth}x{$maxHeight}", 200, 'too_large', 413);
        }
    }

    // The stored name is server-generated; the original name never survives.
    do {
        $name = bin2hex(random_bytes(16)) . '.' . $extension;
    } while (is_file($folder['dir'] . DIRECTORY_SEPARATOR . $name));

    $target = $folder['dir'] . DIRECTORY_SEPARATOR . $name;
    $moved = $realUpload
        ? @move_uploaded_file($file['tmp_name'], $target)
        : @rename($file['tmp_name'], $target);
    if (!$moved) {
        throw new JaError('server error', 'storing the uploaded file failed', 500);
    }

    $data = [
        'file' => $name,
        'folder' => $folderName,
        'size' => $size,
    ];
    $urlBase = $folder['url'] ?? '';
    if (is_string($urlBase) && $urlBase !== '') {
        $data['url'] = rtrim($urlBase, '/') . '/' . $name;
    }

    return $data;
}

/**
 * Records one stored upload in the tracking table (contract B.9): insert
 * (path, unclaimed, now) on the tracking connection before the upload
 * answers. When the insert fails the file just stored is deleted and the
 * upload answers 500 — a tracked file must never exist without its row.
 * Also sets the response's `path` field (the claim value).
 *
 * @param array{connection: string, table: string, ttl_hours: int} $tracking
 */
function ja_v3_record_upload(array $config, array $tracking, array &$data, array $post): void
{
    $path = $data['folder'] . '/' . $data['file'];
    $data['path'] = $path;
    $host = $config['hosts'][$tracking['connection']] ?? null;
    if (!is_array($host)) {
        ja_v3_delete_stored_upload($config, $data, $post);
        throw new JaV3Problem('Server error', 500, 'server_error', 'uploads tracking connection is not configured');
    }
    try {
        $pdo = ja_open_database($host);
        $statement = $pdo->prepare(
            "INSERT INTO {$tracking['table']} (path, claimed, created_at) VALUES (:ja_path, 0, :ja_created_at)"
        );
        $statement->bindValue(':ja_path', $path, PDO::PARAM_STR);
        $statement->bindValue(':ja_created_at', gmdate('Y-m-d H:i:s'), PDO::PARAM_STR);
        $statement->execute();
    } catch (Throwable $e) {
        ja_v3_delete_stored_upload($config, $data, $post);
        throw new JaV3Problem('Server error', 500, 'server_error', 'recording the upload failed: ' . $e->getMessage());
    }
}

/** Deletes the file a stored upload just wrote (recording failed, B.9). */
function ja_v3_delete_stored_upload(array $config, array $data, array $post): void
{
    $resolved = ja_v3_resolve_upload_path($config, $data['folder'] . '/' . $data['file']);
    if ($resolved !== null && is_file($resolved)) {
        @unlink($resolved);
    }
}

/**
 * The opportunistic unclaimed-file sweep (contract B.9.3): on a v3 upload,
 * at most once per fixed 1-hour interval (a small stamp file beside the
 * uploads in PHP), delete unclaimed files older than the time-to-live and
 * their rows, at most 100 per sweep. Failures are logged and never fail the
 * upload; one bad row does not stop the sweep.
 *
 * @param array{connection: string, table: string, ttl_hours: int} $tracking
 */
function ja_v3_sweep_uploads(array $config, array $tracking): void
{
    try {
        if (!ja_v3_sweep_due($config)) {
            return;
        }
        $host = $config['hosts'][$tracking['connection']] ?? null;
        if (!is_array($host)) {
            return;
        }
        $pdo = ja_open_database($host);
        $cutoff = gmdate('Y-m-d H:i:s', time() - $tracking['ttl_hours'] * 3600);
        $statement = $pdo->prepare(
            "SELECT path FROM {$tracking['table']} WHERE claimed = 0 AND created_at < :ja_cutoff ORDER BY created_at ASC"
        );
        $statement->bindValue(':ja_cutoff', $cutoff, PDO::PARAM_STR);
        $statement->execute();
        // Cap the rows read here, in PHP, instead of a SQL LIMIT: LIMIT is a
        // syntax error on SQL Server and Oracle, where the sweep's SELECT
        // would fail every time and delete nothing.
        $paths = [];
        while (count($paths) < 100) {
            $path = $statement->fetchColumn();
            if ($path === false || !is_string($path)) {
                break;
            }
            $paths[] = $path;
        }
        foreach ($paths as $path) {
            if (!is_string($path)) {
                continue;
            }
            $resolved = ja_v3_resolve_upload_path($config, $path);
            if ($resolved === null) {
                ja_log($config, 'v3 upload sweep skipped a path outside the upload folders', $path);
                continue;
            }
            if (is_file($resolved) && !@unlink($resolved)) {
                ja_log($config, 'v3 upload sweep could not delete a file', $path);
                continue;
            }
            $delete = $pdo->prepare("DELETE FROM {$tracking['table']} WHERE path = :ja_path AND claimed = 0");
            $delete->bindValue(':ja_path', $path, PDO::PARAM_STR);
            $delete->execute();
        }
    } catch (Throwable $e) {
        ja_log($config, 'v3 upload sweep failed', $e->getMessage());
    }
}

/**
 * Whether a sweep is due: at most once per fixed 1-hour interval, tracked by
 * a small stamp file (`ja_sweep_stamp`) in the first configured upload
 * folder's directory. The stamp is recorded BEFORE the sweep runs, so a
 * failing sweep does not retry on every upload; a stamp that cannot be
 * written means no sweep this time. No folder configured means no sweep.
 */
function ja_v3_sweep_due(array $config): bool
{
    $uploads = is_array($config['uploads'] ?? null) ? $config['uploads'] : [];
    $folders = is_array($uploads['folders'] ?? null) ? $uploads['folders'] : [];
    $stamp = null;
    foreach ($folders as $folder) {
        $dir = is_array($folder) ? ($folder['dir'] ?? null) : null;
        if (is_string($dir) && $dir !== '' && is_dir($dir)) {
            $stamp = $dir . DIRECTORY_SEPARATOR . 'ja_sweep_stamp';
            break;
        }
    }
    if ($stamp === null) {
        return false;
    }
    $now = time();
    if (is_file($stamp)) {
        $modified = @filemtime($stamp);
        if ($modified !== false && $now - $modified < 3600) {
            return false;
        }
    }
    return @file_put_contents($stamp, gmdate('c', $now)) !== false;
}

/**
 * Resolves a tracking row's path (`<folder>/<file>`) to a filesystem path
 * inside the configured upload folders, or null when it points elsewhere
 * (contract B.9.3): the folder name must be configured and the file name
 * must be a plain name resolving directly inside that folder's directory.
 */
function ja_v3_resolve_upload_path(array $config, string $path): ?string
{
    $slash = strpos($path, '/');
    if ($slash === false) {
        return null;
    }
    $folderName = substr($path, 0, $slash);
    $fileName = substr($path, $slash + 1);
    if ($folderName === '' || $fileName === '' || str_contains($fileName, '/') || str_contains($fileName, '\\')) {
        return null;
    }
    $uploads = is_array($config['uploads'] ?? null) ? $config['uploads'] : [];
    $folders = is_array($uploads['folders'] ?? null) ? $uploads['folders'] : [];
    $folder = $folders[$folderName] ?? null;
    $dir = is_array($folder) ? ($folder['dir'] ?? null) : null;
    if (!is_string($dir) || $dir === '') {
        return null;
    }
    $realDir = realpath($dir);
    if ($realDir === false) {
        return null;
    }
    $target = $realDir . DIRECTORY_SEPARATOR . $fileName;
    // A plain file name cannot escape, but resolve and check anyway: a
    // symlink or a `..` segment must never be followed outside the folder.
    $resolvedDir = realpath(dirname($target));
    if ($resolvedDir === false || $resolvedDir !== $realDir) {
        return null;
    }
    if (basename($target) !== $fileName) {
        return null;
    }
    return $target;
}
