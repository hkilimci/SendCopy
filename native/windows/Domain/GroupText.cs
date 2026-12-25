using System.Text;

namespace SendCopy.Domain;

/// Decides which copied text goes to the group by itself. A text never goes back to the group that it came from.
/// All texts have portable line ends, because a received text gets the ones of Windows.
public sealed class GroupText
{
    /// The relay takes messages of up to 512 KB.
    private const int MaxBytes = 400_000;

    private string? _last;

    /// The text of an item that the user just copied, if the group should get it.
    public string? Next(string? text)
    {
        if (string.IsNullOrWhiteSpace(text) || text == _last || MessageSize(text) > MaxBytes) return null;
        return _last = text;
    }

    /// The group did not get this text, so the user can copy it again.
    public void Failed(string text)
    {
        if (text == _last) _last = null;
    }

    public void Received(string? text) => _last = text ?? _last;

    /// A quote or a line break takes more space in a message than in the text.
    private static int MessageSize(string text) =>
        Encoding.UTF8.GetByteCount(text) + text.Sum(c => c < ' ' ? 5 : c is '"' or '\\' ? 1 : 0);
}
