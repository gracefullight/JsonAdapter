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
            return await RunAsync(http, cancellationToken);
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

    private async Task<(int, Dictionary<string, object?>)> RunAsync(HttpContext http, CancellationToken cancellationToken)
    {
        if (http.Request.Method != "POST")
        {
            throw new JaError("method not allowed", $"upload got {http.Request.Method}", 405);
        }

        // Uploads are writes: no configured auth hook, no upload.
        if (auth is null)
        {
            throw new JaError("unauthorized", "auth hook is not configured; uploads are refused");
        }
        if (!await auth.AuthorizeAsync(new JsonAdapterAuthContext { Method = "POST", IsWrite = true, Http = http }, cancellationToken))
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
            throw new JaError("upload refused", "file field missing");
        }

        var file = form.Files["file"];
        if (file is null)
        {
            throw new JaError("upload refused", "file field missing");
        }

        var uploads = config.Uploads;

        // folder: a configured name mapped to a server directory. The client
        // string is never used as a path.
        var folderName = form["folder"].ToString();
        if (string.IsNullOrEmpty(folderName))
        {
            throw new JaError("upload refused", "folder missing");
        }
        if (!uploads.Folders.TryGetValue(folderName, out var folder) || string.IsNullOrEmpty(folder.Dir))
        {
            throw new JaError("upload refused", $"folder {folderName} is not configured");
        }
        if (!Directory.Exists(folder.Dir))
        {
            throw new JaError("upload refused", $"folder directory missing on disk: {folder.Dir}");
        }

        // type: a configured rule group, or the configured default.
        var typeName = form["type"].ToString();
        if (string.IsNullOrEmpty(typeName))
        {
            typeName = uploads.DefaultType;
        }
        if (string.IsNullOrEmpty(typeName) || !uploads.Types.TryGetValue(typeName, out var type))
        {
            throw new JaError("upload refused", $"upload type is not configured: {(typeName ?? "NULL")}");
        }

        // Real size from the received file, not the client's claim.
        var size = file.Length;
        var maxSize = type.MaxSize;
        if (maxSize > 0 && size > maxSize)
        {
            throw new JaError("upload refused", $"file is {size} bytes, max {maxSize}");
        }

        // Extension from the original name, checked against the allowed list.
        var extension = Path.GetExtension(file.FileName).TrimStart('.').ToLowerInvariant();
        if (extension.Length == 0 || !type.Extensions.Contains(extension))
        {
            throw new JaError("upload refused", $"extension {extension} not allowed");
        }

        // Content type determined from the file itself, never from the client.
        var head = await ReadHeadAsync(file, cancellationToken);
        var mime = FileSignature.Detect(head);
        if (!type.MimeTypes.Contains(mime))
        {
            throw new JaError("upload refused", $"mime type {mime} not allowed");
        }

        // Types with dimension limits, and every image, must decode within the limits.
        var maxWidth = type.MaxWidth ?? 0;
        var maxHeight = type.MaxHeight ?? 0;
        if (maxWidth > 0 || maxHeight > 0 || mime.StartsWith("image/", StringComparison.Ordinal))
        {
            if (!ImageDimensions.TryGetSize(head, out var width, out var height))
            {
                throw new JaError("upload refused", "file does not decode as an image");
            }
            if ((maxWidth > 0 && width > maxWidth) || (maxHeight > 0 && height > maxHeight))
            {
                throw new JaError("upload refused", $"image is {width}x{height}, max {maxWidth}x{maxHeight}");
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
            throw new JaError("server error", "storing the uploaded file failed: " + e.Message, 500);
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

        return (200, new Dictionary<string, object?> { ["code"] = 1, ["data"] = data });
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
