using System.IO.Compression;

namespace JsonAdapter.Tests;

/// <summary>
/// Builds tiny valid PNGs in memory so the adapter's header-level dimension
/// parser has real images to read (the PHP suite generates PNG fixtures the
/// same way).
/// </summary>
internal static class PngBuilder
{
    public static byte[] Build(int width, int height)
    {
        using var image = new MemoryStream();
        image.Write([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
        WriteChunk(image, "IHDR", ChunkIhdr(width, height));
        WriteChunk(image, "IDAT", ChunkIdat(width, height));
        WriteChunk(image, "IEND", []);
        return image.ToArray();
    }

    private static byte[] ChunkIhdr(int width, int height)
    {
        var data = new byte[13];
        data[0] = (byte)(width >> 24);
        data[1] = (byte)(width >> 16);
        data[2] = (byte)(width >> 8);
        data[3] = (byte)width;
        data[4] = (byte)(height >> 24);
        data[5] = (byte)(height >> 16);
        data[6] = (byte)(height >> 8);
        data[7] = (byte)height;
        data[8] = 8; // bit depth
        data[9] = 0; // grayscale
        return data;
    }

    private static byte[] ChunkIdat(int width, int height)
    {
        var raw = new byte[height * (1 + width)];
        for (var row = 0; row < height; row++)
        {
            raw[row * (1 + width)] = 0; // no filter
        }
        using var compressed = new MemoryStream();
        using (var zlib = new ZLibStream(compressed, CompressionLevel.SmallestSize))
        {
            zlib.Write(raw);
        }
        return compressed.ToArray();
    }

    private static void WriteChunk(MemoryStream image, string type, byte[] data)
    {
        var chunk = new byte[12 + data.Length];
        chunk[0] = (byte)(data.Length >> 24);
        chunk[1] = (byte)(data.Length >> 16);
        chunk[2] = (byte)(data.Length >> 8);
        chunk[3] = (byte)data.Length;
        for (var i = 0; i < 4; i++)
        {
            chunk[4 + i] = (byte)type[i];
        }
        data.CopyTo(chunk, 8);
        var crc = Crc32(chunk, 4, 4 + data.Length);
        chunk[chunk.Length - 4] = (byte)(crc >> 24);
        chunk[chunk.Length - 3] = (byte)(crc >> 16);
        chunk[chunk.Length - 2] = (byte)(crc >> 8);
        chunk[chunk.Length - 1] = (byte)crc;
        image.Write(chunk);
    }

    private static uint Crc32(byte[] data, int offset, int count)
    {
        uint crc = 0xFFFFFFFF;
        for (var i = offset; i < offset + count; i++)
        {
            crc ^= data[i];
            for (var bit = 0; bit < 8; bit++)
            {
                crc = (crc >> 1) ^ (0xEDB88320 & (uint)(-(int)(crc & 1)));
            }
        }
        return ~crc;
    }
}
