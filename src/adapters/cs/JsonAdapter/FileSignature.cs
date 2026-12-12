namespace JsonAdapter;

/// <summary>
/// Content-detected types for the upload policy: signatures read from the
/// file head decide, never the client's declared content type. Covers the
/// formats the upload rules name (png, jpeg, gif, webp, pdf) plus plain text,
/// which is what PHP's finfo answers for those in the reference adapter;
/// anything else reports application/octet-stream and needs its own rule.
/// </summary>
public static class FileSignature
{
    public static string Detect(ReadOnlySpan<byte> head)
    {
        if (head.Length >= 8
            && head[0] == 0x89 && head[1] == 0x50 && head[2] == 0x4E && head[3] == 0x47
            && head[4] == 0x0D && head[5] == 0x0A && head[6] == 0x1A && head[7] == 0x0A)
        {
            return "image/png";
        }
        if (head.Length >= 3 && head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF)
        {
            return "image/jpeg";
        }
        if (head.Length >= 6 && (head[..6].SequenceEqual("GIF87a"u8) || head[..6].SequenceEqual("GIF89a"u8)))
        {
            return "image/gif";
        }
        if (head.Length >= 12 && head[..4].SequenceEqual("RIFF"u8) && head.Slice(8, 4).SequenceEqual("WEBP"u8))
        {
            return "image/webp";
        }
        if (head.Length >= 5 && head[..5].SequenceEqual("%PDF-"u8))
        {
            return "application/pdf";
        }
        return LooksLikeText(head) ? "text/plain" : "application/octet-stream";
    }

    /// <summary>No NUL and no control characters beyond the whitespace ones: what libmagic answers text/plain for.</summary>
    private static bool LooksLikeText(ReadOnlySpan<byte> head)
    {
        if (head.Length == 0)
        {
            return false;
        }
        foreach (var b in head)
        {
            if (b == 0)
            {
                return false;
            }
            if (b < 0x20 && b is not (0x09 or 0x0A or 0x0D or 0x0C or 0x1B))
            {
                return false;
            }
        }
        return true;
    }
}
