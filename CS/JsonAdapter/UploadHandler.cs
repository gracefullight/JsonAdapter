using System.Security.Cryptography;

namespace JsonAdapter;

/// <summary>
/// The upload endpoint's policy, mirrored from the PHP reference
/// implementation (PHP/src/upload_handler.php). Every rule comes from server
/// configuration; the client's type, size, folder, file name and declared
/// content type are never trusted. The contract is docs/backend-contract.md.
/// </summary>
public sealed class UploadHandler(JsonAdapterOptions config, IJsonAdapterAuth? auth, JaLogger logger)
{
    public async Task<(int Status, Dictionary<string, object?> Body)> HandleAsync(HttpContext http, CancellationToken cancellationToken)
    {
        var ip = http.Connection.RemoteIpAddress?.ToString();
        try
        {
            var data = await RunAsync(http, isV3: false, cancellationToken);
            return (200, new Dictionary<string, object?> { ["code"] = 1, ["data"] = data });
        }
        catch (JaError e)
        {
            logger.Event(config, ip, "upload refused: " + e.ClientMessage, e.LogDetail);
            return (e.Status, JaResponse.ErrorBody(config, e.ClientMessage, e.LogDetail));
        }
        catch (Exception e)
        {
            var detail = e.GetType().Name + ": " + e.Message;
            logger.Event(config, ip, "upload failed", detail);
            return (500, JaResponse.ErrorBody(config, "server error", detail));
        }
    }

    /// <summary>
    /// The v3 upload (X-JA-Version: 3): the same server-side rules, but the
    /// success body is the bare data object with 201 Created and failures are
    /// RFC 9457 problem details per contract B.7.
    /// </summary>
    public async Task<JaV3Response> HandleV3Async(HttpContext http, CancellationToken cancellationToken)
    {
        var ip = http.Connection.RemoteIpAddress?.ToString();
        try
        {
            var data = await RunAsync(http, isV3: true, cancellationToken);
            return new JaV3Response(201, data, IsProblem: false);
        }
        catch (JaError e)
        {
            logger.Event(config, ip, "upload refused: " + e.ClientMessage, e.LogDetail);
            var (status, code) = JaProblem.OfError(e);
            return new JaV3Response(status, JaProblem.Body(status, code, e.LogDetail, config.Debug), IsProblem: true);
        }
        catch (Exception e)
        {
            var detail = e.GetType().Name + ": " + e.Message;
            logger.Event(config, ip, "upload failed", detail);
            return new JaV3Response(500, JaProblem.Body(500, "server_error", detail, config.Debug), IsProblem: true);
        }
    }

    private async Task<Dictionary<string, object?>> RunAsync(HttpContext http, bool isV3, CancellationToken cancellationToken)
    {
        // Idempotency is supported for writes and batches only (contract
        // B.2.4): a v3 upload carrying the header is refused before auth runs.
        if (isV3 && http.Request.Headers.ContainsKey("Idempotency-Key"))
        {
            throw new JaError("bad request", "Idempotency-Key is not supported for uploads", 400, "bad_request");
        }
        if (http.Request.Method != "POST")
        {
            throw new JaError("method not allowed", $"upload got {http.Request.Method}", 405, "wrong_method");
        }

        // Uploads are writes: no configured auth hook, no upload.
        if (auth is null)
        {
            throw new JaError("unauthorized", "auth hook is not configured; uploads are refused", 200, "forbidden", 403);
        }
        if (isV3)
        {
            // The v3 hook separates 401 from 403; a throwing hook is a refusal either way.
            JsonAdapterAuthResult verdict;
            try
            {
                // Go through the outcome form (which wraps AuthorizeV3Async
                // by default) so a hook supplying server values is honoured
                // here too, exactly as on the query paths.
                var outcome = await auth.AuthorizeV3OutcomeAsync(new JsonAdapterAuthContext { Method = "POST", IsWrite = true, Http = http, Operation = "upload" }, cancellationToken);
                verdict = outcome.Result;
            }
            catch (Exception e)
            {
                throw new JaError("unauthorized", $"auth hook failed: {e.Message}", 200, "forbidden", 403);
            }
            if (verdict == JsonAdapterAuthResult.Unauthenticated)
            {
                throw new JaError("unauthorized", "auth hook reports no identity for the upload", 200, "unauthenticated", 401);
            }
            if (verdict == JsonAdapterAuthResult.Deny)
            {
                throw new JaError("unauthorized", "auth hook denied the upload", 200, "forbidden", 403);
            }
        }
        else if (!await auth.AuthorizeAsync(new JsonAdapterAuthContext { Method = "POST", IsWrite = true, Http = http }, cancellationToken))
        {
            throw new JaError("unauthorized", "auth hook denied the upload");
        }

        IFormCollection form;
        try
        {
            form = await http.Request.ReadFormAsync(cancellationToken);
        }
        catch (Exception e) when (e is not JaError)
        {
            throw new JaError("upload refused", "file field missing", 200, "bad_request", 400);
        }

        var file = form.Files["file"];
        if (file is null)
        {
            throw new JaError("upload refused", "file field missing", 200, "bad_request", 400);
        }

        var uploads = config.Uploads;

        // folder: a configured name mapped to a server directory. The client
        // string is never used as a path.
        var folderName = form["folder"].ToString();
        if (string.IsNullOrEmpty(folderName))
        {
            throw new JaError("upload refused", "folder missing", 200, "bad_request", 400);
        }
        if (!uploads.Folders.TryGetValue(folderName, out var folder) || string.IsNullOrEmpty(folder.Dir))
        {
            throw new JaError("upload refused", $"folder {folderName} is not configured", 200, "bad_request", 400);
        }
        if (!Directory.Exists(folder.Dir))
        {
            throw new JaError("upload refused", $"folder directory missing on disk: {folder.Dir}", 200, "server_error", 500);
        }

        // type: a configured rule group, or the configured default.
        var typeName = form["type"].ToString();
        if (string.IsNullOrEmpty(typeName))
        {
            typeName = uploads.DefaultType;
        }
        if (string.IsNullOrEmpty(typeName) || !uploads.Types.TryGetValue(typeName, out var type))
        {
            // No configured rule group allows the upload: 415 unsupported_type,
            // like a disallowed extension/MIME (contract B.9). The v2 status
            // stays 200; only the v3 problem mapping changes.
            throw new JaError("upload refused", $"upload type is not configured: {(typeName ?? "NULL")}", 200, "unsupported_type", 415);
        }

        // Real size from the received file, not the client's claim.
        var size = file.Length;
        var maxSize = type.MaxSize;
        if (maxSize > 0 && size > maxSize)
        {
            throw new JaError("upload refused", $"file is {size} bytes, max {maxSize}", 200, "too_large", 413);
        }

        // Extension from the original name, checked against the allowed list.
        var extension = Path.GetExtension(file.FileName).TrimStart('.').ToLowerInvariant();
        if (extension.Length == 0 || !type.Extensions.Contains(extension))
        {
            throw new JaError("upload refused", $"extension {extension} not allowed", 200, "unsupported_type", 415);
        }

        // Content type determined from the file itself, never from the client.
        var head = await ReadHeadAsync(file, cancellationToken);
        var mime = FileSignature.Detect(head);
        if (!type.MimeTypes.Contains(mime))
        {
            throw new JaError("upload refused", $"mime type {mime} not allowed", 200, "unsupported_type", 415);
        }

        // Types with dimension limits, and every image, must decode within the limits.
        var maxWidth = type.MaxWidth ?? 0;
        var maxHeight = type.MaxHeight ?? 0;
        if (maxWidth > 0 || maxHeight > 0 || mime.StartsWith("image/", StringComparison.Ordinal))
        {
            if (!ImageDimensions.TryGetSize(head, out var width, out var height))
            {
                throw new JaError("upload refused", "file does not decode as an image", 200, "unsupported_type", 415);
            }
            if ((maxWidth > 0 && width > maxWidth) || (maxHeight > 0 && height > maxHeight))
            {
                // The contract maps an over-limit image to 413 too_large, like an oversize file.
                throw new JaError("upload refused", $"image is {width}x{height}, max {maxWidth}x{maxHeight}", 200, "too_large", 413);
            }
        }

        // The stored name is server-generated; the original name never survives.
        string name;
        do
        {
            name = RandomNumberGenerator.GetHexString(16, lowercase: true) + "." + extension;
        }
        while (File.Exists(Path.Combine(folder.Dir, name)));

        var target = Path.Combine(folder.Dir, name);
        try
        {
            await using var targetStream = new FileStream(target, FileMode.Create, FileAccess.Write, FileShare.None);
            await using var source = file.OpenReadStream();
            await source.CopyToAsync(targetStream, cancellationToken);
        }
        catch (Exception e) when (e is not JaError)
        {
            try
            {
                File.Delete(target);
            }
            catch (IOException)
            {
                // Nothing left to clean; the refusal below is what the client sees.
            }
            throw new JaError("server error", "storing the uploaded file failed: " + e.Message, 500, "server_error");
        }

        var data = new Dictionary<string, object?>
        {
            ["file"] = name,
            ["folder"] = folderName,
            ["size"] = size,
        };
        var urlBase = folder.Url;
        if (!string.IsNullOrEmpty(urlBase))
        {
            data["url"] = urlBase.TrimEnd('/') + "/" + name;
        }

        return data;
    }

    /// <summary>
    /// Up to 1 MiB from the head of the file: signatures live at the start,
    /// and libmagic-class detection (PHP's finfo) reads a bounded buffer too.
    /// </summary>
    private static async Task<byte[]> ReadHeadAsync(IFormFile file, CancellationToken cancellationToken)
    {
        await using var stream = file.OpenReadStream();
        var head = new byte[Math.Min(stream.Length, 1024 * 1024)];
        var read = 0;
        while (read < head.Length)
        {
            var count = await stream.ReadAsync(head.AsMemory(read, head.Length - read), cancellationToken);
            if (count == 0)
            {
                break;
            }
            read += count;
        }
        if (read < head.Length)
        {
            Array.Resize(ref head, read);
        }
        return head;
    }
}
