using System.Buffers.Binary;

namespace SendCopy.Domain;

/// Limits for images. The data can come from another device, and a small file can declare a huge image.
public static class PngImage
{
    public const int MaxSide = 8192;
    public const int MaxPixels = 16_000_000;

    public static bool IsAcceptable(long width, long height) => width is > 0 and <= MaxSide && height is > 0 and <= MaxSide && width * height <= MaxPixels;

    /// Reads the declared size without decoding the image. False when this is no PNG or when it is too large.
    public static bool IsSafe(ReadOnlySpan<byte> data) =>
        data.Length >= 24 && data[0] == 0x89 && data[1..8].SequenceEqual("PNG\r\n\u001a\n"u8) && Size(data) is var (width, height) && IsAcceptable(width, height);

    /// The declared size of an image that is safe.
    public static (long Width, long Height) Size(ReadOnlySpan<byte> data) => (BinaryPrimitives.ReadUInt32BigEndian(data[16..]), BinaryPrimitives.ReadUInt32BigEndian(data[20..]));
}
