using System.Text;

namespace SendCopy.Domain;

/// QR code of a pairing code, which a phone scans. It knows only what such a short text needs:
/// bytes, error correction M, and the versions 1 to 3, whose data is one block. See ISO/IEC 18004.
public sealed class QrCode
{
    /// Bytes for data and for error correction in versions 1 to 3.
    private static readonly (int Data, int Correction)[] Versions = [(16, 10), (28, 16), (44, 26)];
    private static readonly Func<int, int, bool>[] Masks =
    [
        (x, y) => (x + y) % 2 == 0,
        (_, y) => y % 2 == 0,
        (x, _) => x % 3 == 0,
        (x, y) => (x + y) % 3 == 0,
        (x, y) => (x / 3 + y / 2) % 2 == 0,
        (x, y) => x * y % 2 + x * y % 3 == 0,
        (x, y) => (x * y % 2 + x * y % 3) % 2 == 0,
        (x, y) => ((x + y) % 2 + x * y % 3) % 2 == 0,
    ];

    private readonly bool[,] _isDark;
    /// Modules that the format of a QR code sets. Data and masks leave them alone.
    private readonly bool[,] _isFixed;

    /// Modules on each side, without the light border that a reader needs.
    public int Size { get; }
    public bool this[int x, int y] => _isDark[x, y];

    private QrCode(int version)
    {
        Size = 17 + 4 * version;
        (_isDark, _isFixed) = (new bool[Size, Size], new bool[Size, Size]);
        for (var i = 0; i < Size; i++)
        {
            Fix(6, i, i % 2 == 0);
            Fix(i, 6, i % 2 == 0);
        }
        // Position marks in three corners, each with a light border.
        foreach (var (cornerX, cornerY) in new[] { (3, 3), (Size - 4, 3), (3, Size - 4) })
            Square(cornerX, cornerY, 4, distance => distance is not (2 or 4));
        if (version > 1) Square(Size - 7, Size - 7, 2, distance => distance != 1);
        // Reserves the place. The mask decides the values.
        SetFormat(0);
    }

    private QrCode(QrCode other) => (Size, _isDark, _isFixed) = (other.Size, (bool[,])other._isDark.Clone(), other._isFixed);

    /// Null when the text is too long for the versions here.
    public static QrCode? Of(string text)
    {
        var bytes = Encoding.UTF8.GetBytes(text);
        // Four bits for the kind of data and eight for the length.
        var version = Array.FindIndex(Versions, v => bytes.Length + 2 <= v.Data) + 1;
        if (version == 0) return null;
        var (data, correction) = Versions[version - 1];
        var plain = new QrCode(version);
        plain.Place(WithCorrection(Fill(bytes, data), correction));
        return Enumerable.Range(0, Masks.Length).Select(plain.Masked).MinBy(code => code.Penalty());
    }

    /// The text as a bit stream, filled up to `size` bytes.
    private static byte[] Fill(byte[] text, int size)
    {
        var data = new byte[size];
        data[0] = (byte)(0b0100 << 4 | text.Length >> 4);
        data[1] = (byte)(text.Length << 4);
        for (var i = 0; i < text.Length; i++)
        {
            data[i + 1] |= (byte)(text[i] >> 4);
            data[i + 2] = (byte)(text[i] << 4);
        }
        for (var i = text.Length + 2; i < size; i++) data[i] = (byte)((i - text.Length) % 2 == 0 ? 0xEC : 0x11);
        return data;
    }

    /// Appends the Reed-Solomon remainder, with which a reader repairs damaged parts.
    private static byte[] WithCorrection(byte[] data, int count)
    {
        // Product of (x - 2^i). The highest factor is always 1 and is left out.
        var divisor = new byte[count];
        divisor[^1] = 1;
        byte root = 1;
        for (var i = 0; i < count; i++, root = Multiply(root, 2))
            for (var j = 0; j < count; j++)
                divisor[j] = (byte)(Multiply(divisor[j], root) ^ (j + 1 < count ? divisor[j + 1] : 0));

        var remainder = new byte[count];
        foreach (var value in data)
        {
            var factor = (byte)(value ^ remainder[0]);
            for (var j = 0; j < count; j++)
                remainder[j] = (byte)((j + 1 < count ? remainder[j + 1] : 0) ^ Multiply(divisor[j], factor));
        }
        return [.. data, .. remainder];
    }

    /// Product in the finite field of QR codes.
    private static byte Multiply(byte a, byte b)
    {
        var product = 0;
        for (var bit = 7; bit >= 0; bit--) product = product << 1 ^ (product >> 7) * 0x11D ^ (b >> bit & 1) * a;
        return (byte)product;
    }

    private void Fix(int x, int y, bool isDark) => (_isDark[x, y], _isFixed[x, y]) = (isDark, true);

    private void Square(int centerX, int centerY, int radius, Predicate<int> isDark)
    {
        for (var y = Math.Max(0, centerY - radius); y <= Math.Min(Size - 1, centerY + radius); y++)
            for (var x = Math.Max(0, centerX - radius); x <= Math.Min(Size - 1, centerX + radius); x++)
                Fix(x, y, isDark(Math.Max(Math.Abs(x - centerX), Math.Abs(y - centerY))));
    }

    /// Writes the number of the mask twice around the position marks. Error correction M has the bits 00.
    private void SetFormat(int mask)
    {
        var remainder = mask;
        for (var i = 0; i < 10; i++) remainder = remainder << 1 ^ (remainder >> 9) * 0x537;
        var bits = (mask << 10 | remainder) ^ 0x5412;
        bool Bit(int i) => (bits >> i & 1) == 1;

        for (var i = 0; i < 15; i++)
        {
            Fix(8, i switch { < 6 => i, < 8 => i + 1, _ => Size - 15 + i }, Bit(i));
            Fix(i switch { < 8 => Size - 1 - i, 8 => 7, _ => 14 - i }, 8, Bit(i));
        }
        Fix(8, Size - 8, true);
    }

    /// Fills the free modules in columns of two, from the lower right corner up and down.
    private void Place(byte[] data)
    {
        var bit = 0;
        var isUpward = true;
        for (var right = Size - 1; right > 0; right -= 2, isUpward = !isUpward)
        {
            // The column of the timing marks is not part of a pair.
            if (right == 6) right--;
            for (var i = 0; i < Size; i++)
                for (var x = right; x > right - 2; x--)
                {
                    var y = isUpward ? Size - 1 - i : i;
                    if (_isFixed[x, y] || bit == data.Length * 8) continue;
                    _isDark[x, y] = (data[bit / 8] >> 7 - bit % 8 & 1) == 1;
                    bit++;
                }
        }
    }

    private QrCode Masked(int mask)
    {
        var code = new QrCode(this);
        for (var y = 0; y < Size; y++)
            for (var x = 0; x < Size; x++)
                if (!_isFixed[x, y]) code._isDark[x, y] ^= Masks[mask](x, y);
        code.SetFormat(mask);
        return code;
    }

    /// How hard the code is to read. The mask with the lowest value wins.
    private int Penalty()
    {
        var penalty = 0;
        for (var line = 0; line < Size; line++)
        {
            penalty += LinePenalty([.. Enumerable.Range(0, Size).Select(i => _isDark[i, line])]);
            penalty += LinePenalty([.. Enumerable.Range(0, Size).Select(i => _isDark[line, i])]);
        }
        var dark = 0;
        for (var y = 0; y < Size; y++)
            for (var x = 0; x < Size; x++)
            {
                if (_isDark[x, y]) dark++;
                // Squares of one color.
                if (x > 0 && y > 0 && _isDark[x, y] == _isDark[x - 1, y] && _isDark[x, y] == _isDark[x, y - 1]
                    && _isDark[x, y] == _isDark[x - 1, y - 1]) penalty += 3;
            }
        // Ten points for each full five percent away from an equal number of dark and light modules.
        return penalty + Math.Abs(dark * 20 - Size * Size * 10) / (Size * Size) * 10;
    }

    /// Long runs of one color, and parts that look like a position mark.
    private static int LinePenalty(bool[] line)
    {
        var penalty = 0;
        for (int start = 0, end; start < line.Length; start = end)
        {
            end = start + 1;
            while (end < line.Length && line[end] == line[start]) end++;
            if (end - start >= 5) penalty += end - start - 2;
        }
        bool IsLight(int from) => from >= 0 && from + 4 <= line.Length && !line.AsSpan(from, 4).Contains(true);
        for (var i = 0; i + 7 <= line.Length; i++)
            if (line.AsSpan(i, 7).SequenceEqual([true, false, true, true, true, false, true]) && (IsLight(i - 4) || IsLight(i + 7)))
                penalty += 40;
        return penalty;
    }
}
