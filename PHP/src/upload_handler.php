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

function ja_run_upload(array $config, array $files, array $post, bool $realUpload): array
{
    // Uploads are writes: no configured auth hook, no upload.
    if (!ja_auth_configured($config)) {
        throw new JaError('unauthorized', 'auth hook is not configured; uploads are refused');
    }
    if (!ja_call_auth_hook($config, 'POST', true)) {
        throw new JaError('unauthorized', 'auth hook denied the upload');
    }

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
        throw new JaError('upload refused', 'upload type is not configured: ' . var_export($typeName, true));
    }

    // Real size from the received file, not the client's claim.
    $size = (int) filesize($file['tmp_name']);
    $maxSize = (int) ($type['max_size'] ?? 0);
    if ($maxSize > 0 && $size > $maxSize) {
        throw new JaError('upload refused', "file is $size bytes, max $maxSize");
    }

    // Extension from the original name, checked against the allowed list.
    $originalName = is_string($file['name'] ?? null) ? $file['name'] : '';
    $extension = strtolower(pathinfo($originalName, PATHINFO_EXTENSION));
    $allowedExtensions = is_array($type['extensions'] ?? null) ? $type['extensions'] : [];
    if ($extension === '' || !in_array($extension, $allowedExtensions, true)) {
        throw new JaError('upload refused', "extension $extension not allowed");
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
        throw new JaError('upload refused', "mime type " . var_export($mime, true) . " not allowed");
    }

    // Types with dimension limits must decode as images, within the limits.
    if (isset($type['max_width']) || isset($type['max_height']) || str_starts_with($mime, 'image/')) {
        $imageInfo = @getimagesize($file['tmp_name']);
        if ($imageInfo === false) {
            throw new JaError('upload refused', 'file does not decode as an image');
        }
        [$width, $height] = $imageInfo;
        $maxWidth = (int) ($type['max_width'] ?? 0);
        $maxHeight = (int) ($type['max_height'] ?? 0);
        if (($maxWidth > 0 && $width > $maxWidth) || ($maxHeight > 0 && $height > $maxHeight)) {
            throw new JaError('upload refused', "image is {$width}x{$height}, max {$maxWidth}x{$maxHeight}");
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

    return [200, ['code' => 1, 'data' => $data]];
}
