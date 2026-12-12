namespace JsonAdapter;

/// <summary>
/// Decodes image dimensions from the file head for the upload dimension
/// rules: header-level parsing of png, jpeg, gif and webp, the coverage
/// PHP's getimagesize() gives the reference adapter for the image types the
/// configuration names. An undecodable head is a refusal.
/// </summary>
public static class ImageDimensions
{
    public static bool TryGetSize(ReadOnlySpan<byte> head, out int width, out int height)
    {
        if (Png(head, out width, out height) || Gif(head, out width, out height) || Jpeg(head, out width, out height) || Webp(head, out width, out height))
        {
            return true;
        }
        width = 0;
        height = 0;
        return false;
    }

    private static bool Png(ReadOnlySpan<byte> head, out int width, out int height)
    {
        width = 0;
        height = 0;
        if (head.Length < 24)
        {
            return false;
        }
        width = BigEndian32(head.Slice(16, 4));
        height = BigEndian32(head.Slice(20, 4));
        return width > 0 && height > 0;
    }

    private static bool Gif(ReadOnlySpan<byte> head, out int width, out int height)
    {
        width = 0;
        height = 0;
        if (head.Length < 10 || !(head[..6].SequenceEqual("GIF87a"u8) || head[..6].SequenceEqual("GIF89a"u8)))
        {
            return false;
        }
        width = LittleEndian16(head.Slice(6, 2));
        height = LittleEndian16(head.Slice(8, 2));
        return width > 0 && height > 0;
    }

    private static bool Jpeg(ReadOnlySpan<byte> head, out int width, out int height)
    {
        width = 0;
        height = 0;
        if (head.Length < 4 || head[0] != 0xFF || head[1] != 0xD8)
        {
            return false;
        }
        var i = 2;
        while (i + 4 < head.Length)
        {
            if (head[i] != 0xFF)
            {
                i++;
                continue;
            }
            var marker = head[i + 1];
            if (marker is 0xFF or 0x00 or 0x01 or >= 0xD0 and <= 0xD7)
            {
                i += 2;
                continue;
            }
            if (marker == 0xDA)
            {
                // Start of scan: the frame size never follows it.
                return false;
            }
            var length = BigEndian16(head.Slice(i + 2, 2));
            if (marker is >= 0xC0 and <= 0xCF and not 0xC4 and not 0xC8 and not 0xCC)
            {
                if (i + 9 > head.Length)
                {
                    return false;
                }
                height = BigEndian16(head.Slice(i + 5, 2));
                width = BigEndian16(head.Slice(i + 7, 2));
                return width > 0 && height > 0;
            }
            if (length <= 0)
            {
                return false;
            }
            i += 2 + length;
        }
        return false;
    }

    private static bool Webp(ReadOnlySpan<byte> head, out int width, out int height)
    {
        width = 0;
        height = 0;
        if (head.Length < 30 || !head[..4].SequenceEqual("RIFF"u8) || !head.Slice(8, 4).SequenceEqual("WEBP"u8))
        {
            return false;
        }
        if (head.Slice(12, 4).SequenceEqual("VP8X"u8))
        {
            width = 1 + (head[24] | (head[25] << 8) | (head[26] << 16));
            height = 1 + (head[27] | (head[28] << 8) | (head[29] << 16));
            return width > 0 && height > 0;
        }
        if (head.Slice(12, 4).SequenceEqual("VP8 "u8))
        {
            // Lossy: a 3-byte frame tag, then the sync code and 14-bit sizes.
            if (head[23] != 0x9D || head[24] != 0x01 || head[25] != 0x2A)
            {
                return false;
            }
            width = (head[26] | (head[27] << 8)) & 0x3FFF;
            height = (head[28] | (head[29] << 8)) & 0x3FFF;
            return width > 0 && height > 0;
        }
        if (head.Slice(12, 4).SequenceEqual("VP8L"u8))
        {
            if (head[20] != 0x2F)
            {
                return false;
            }
            width = 1 + ((head[21] | (head[22] << 8)) & 0x3FFF);
            height = 1 + (((head[22] >> 6) | (head[23] << 2) | (head[24] << 10)) & 0x3FFF);
            return width > 0 && height > 0;
        }
        return false;
    }

    private static int BigEndian16(ReadOnlySpan<byte> bytes) => (bytes[0] << 8) | bytes[1];

    private static int BigEndian32(ReadOnlySpan<byte> bytes) => (bytes[0] << 24) | (bytes[1] << 16) | (bytes[2] << 8) | bytes[3];

    private static int LittleEndian16(ReadOnlySpan<byte> bytes) => bytes[0] | (bytes[1] << 8);
}
