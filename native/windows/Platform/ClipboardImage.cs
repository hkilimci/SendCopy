using System.Buffers.Binary;
using System.Runtime.InteropServices.WindowsRuntime;
using SendCopy.Domain;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace SendCopy.Platform;

/// SendCopy stores images as PNG. Many Windows apps exchange only device independent bitmaps (DIB).
internal static class ClipboardImage
{
    private const int FileHeader = 14, InfoHeader = 40;

    /// Null when the bitmap is damaged or too large.
    public static async Task<byte[]?> PngFromDibAsync(byte[] dib)
    {
        if (BitmapFile(dib) is not { } file) return null;
        var (width, height, pixels) = await DecodeAsync(BitmapDecoder.BmpDecoderId, file);
        using var stream = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
        encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Straight, (uint)width, (uint)height, 96, 96, pixels);
        await encoder.FlushAsync();
        var png = new byte[stream.Size];
        await stream.GetInputStreamAt(0).ReadAsync(png.AsBuffer(), (uint)png.Length, InputStreamOptions.None);
        return png;
    }

    /// Transparent parts become white, because many apps show them black.
    public static async Task<byte[]> DibFromPngAsync(byte[] png)
    {
        if (!PngImage.IsSafe(png)) throw new InvalidDataException("The image is damaged or too large.");
        var (width, height, pixels) = await DecodeAsync(BitmapDecoder.PngDecoderId, png);
        return await Task.Run(() => Dib(width, height, pixels));
    }

    /// 32-bit bitmap from pixels in BGRA order, top row first.
    internal static byte[] Dib(int width, int height, ReadOnlySpan<byte> pixels)
    {
        var dib = new byte[InfoHeader + width * height * 4];
        BinaryPrimitives.WriteInt32LittleEndian(dib, InfoHeader);
        BinaryPrimitives.WriteInt32LittleEndian(dib.AsSpan(4), width);
        BinaryPrimitives.WriteInt32LittleEndian(dib.AsSpan(8), height);
        BinaryPrimitives.WriteInt16LittleEndian(dib.AsSpan(12), 1);
        BinaryPrimitives.WriteInt16LittleEndian(dib.AsSpan(14), 32);
        BinaryPrimitives.WriteInt32LittleEndian(dib.AsSpan(20), width * height * 4);
        for (var y = 0; y < height; y++)
        {
            // A bitmap starts with its bottom row.
            var from = pixels.Slice(y * width * 4, width * 4);
            PutOnWhite(from, dib.AsSpan(InfoHeader + (height - 1 - y) * width * 4, width * 4));
        }
        return dib;
    }

    /// A rectangle of an image with this width, both in BGRA order. Transparent parts become white.
    internal static byte[] Part(int width, ReadOnlySpan<byte> pixels, int left, int top, int partWidth, int partHeight)
    {
        var part = new byte[partWidth * partHeight * 4];
        for (var y = 0; y < partHeight; y++)
            PutOnWhite(pixels.Slice(((top + y) * width + left) * 4, partWidth * 4), part.AsSpan(y * partWidth * 4, partWidth * 4));
        return part;
    }

    private static void PutOnWhite(ReadOnlySpan<byte> from, Span<byte> to)
    {
        for (var x = 0; x < from.Length; x += 4)
        {
            int alpha = from[x + 3];
            for (var c = 0; c < 3; c++) to[x + c] = (byte)((from[x + c] * alpha + 255 * (255 - alpha) + 127) / 255);
            to[x + 3] = 255;
        }
    }

    /// Adds the file header that a bitmap on the clipboard does not have. Null when the bitmap is damaged or too large.
    internal static byte[]? BitmapFile(ReadOnlySpan<byte> dib)
    {
        if (dib.Length < InfoHeader) return null;
        var header = BinaryPrimitives.ReadInt32LittleEndian(dib);
        // The height is negative when the top row comes first.
        var (width, height) = (BinaryPrimitives.ReadInt32LittleEndian(dib[4..]), Math.Abs((long)BinaryPrimitives.ReadInt32LittleEndian(dib[8..])));
        if (header < InfoHeader || header > dib.Length || !PngImage.IsAcceptable(width, height)) return null;
        var (bits, compression) = (BinaryPrimitives.ReadInt16LittleEndian(dib[14..]), BinaryPrimitives.ReadInt32LittleEndian(dib[16..]));
        var colors = (long)BinaryPrimitives.ReadUInt32LittleEndian(dib[32..]);
        if (colors == 0 && bits is > 0 and <= 8) colors = 1 << bits;
        // Color masks follow only the short header. The longer ones contain them.
        var masks = header != InfoHeader ? 0 : compression switch { 3 => 12, 6 => 16, _ => 0 };
        var offset = header + masks + colors * 4;
        if (offset >= dib.Length) return null;

        var file = new byte[FileHeader + dib.Length];
        "BM"u8.CopyTo(file);
        BinaryPrimitives.WriteInt32LittleEndian(file.AsSpan(2), file.Length);
        BinaryPrimitives.WriteInt32LittleEndian(file.AsSpan(10), FileHeader + (int)offset);
        dib.CopyTo(file.AsSpan(FileHeader));
        return file;
    }

    /// Pixels in BGRA order, top row first.
    internal static async Task<(int Width, int Height, byte[] Pixels)> DecodeAsync(Guid format, byte[] file)
    {
        using var stream = new InMemoryRandomAccessStream();
        await stream.WriteAsync(file.AsBuffer());
        stream.Seek(0);
        var decoder = await BitmapDecoder.CreateAsync(format, stream);
        var data = await decoder.GetPixelDataAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Straight, new(), ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage);
        return ((int)decoder.PixelWidth, (int)decoder.PixelHeight, data.DetachPixelData());
    }
}
