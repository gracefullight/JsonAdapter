<?php

declare(strict_types=1);

require_once __DIR__ . '/http.php';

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
function ja_handle_upload_v3(array $config, array $files, array $post, bool $realUpload = true, ?string $idempotencyKey = null): array
{
    try {
        // Idempotency is supported for writes and batches only (contract
        // B.2.4): an upload carrying the header is refused before auth runs.
        if ($idempotencyKey !== null) {
            throw new JaV3Problem('Bad request', 400, 'bad_request', 'Idempotency-Key is not supported for uploads');
        }
        ja_v3_authorize($config, 'upload', null);
        return [201, ja_store_upload($config, $files, $post, $realUpload)];
    } catch (JaV3Problem $e) {
        ja_log($config, 'v3 upload refused: ' . $e->errorCode, $e->getMessage());
        return [$e->status, ja_v3_error_body($config, $e->title, $e->status, $e->errorCode, $e->getMessage()), 'application/problem+json; charset=utf-8'];
    } catch (JaError $e) {
        ja_log($config, 'v3 upload refused: ' . $e->clientMessage, $e->logDetail);
        [$status, $code, $title] = ja_v3_upload_error($e);
        return [$status, ja_v3_error_body($config, $title, $status, $code, $e->logDetail), 'application/problem+json; charset=utf-8'];
    } catch (Throwable $e) {
        $detail = get_class($e) . ': ' . $e->getMessage();
        ja_log($config, 'v3 upload failed', $detail);
        $body = ja_v3_error_body($config, 'Server error', 500, 'server_error', $detail);
        return [500, $body, 'application/problem+json; charset=utf-8'];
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
        'unsupported_type' => [415, 'unsupported_type', 'Unsupported upload type'],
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
