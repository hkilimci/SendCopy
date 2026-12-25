using System.Text;
using SendCopy.Domain;

namespace SendCopy.Session;

/// Stores each entry in its own encrypted file, so a copy writes one entry and a small
/// index instead of the whole history. Not thread safe. `pictureLanguages` are the ones that
/// the text in pictures is read with.
public sealed class HistoryStore(Vault vault, IReadOnlyCollection<string>? pictureLanguages = null)
{
    private const string Folder = "entries", IndexName = "index";
    private readonly IReadOnlyCollection<string> _languages = pictureLanguages ?? [];
    private readonly HashSet<Guid> _stored = [];
    private List<Guid> _unreadable = [];

    /// The texts of pictures are here and not in the entries, so that reading a picture does not write it again.
    /// Older versions saved none.
    private sealed record Index(
        List<Guid> Ids, Dictionary<int, Guid> Pins, Dictionary<Guid, string>? PictureTexts = null, IReadOnlyCollection<string>? PictureLanguages = null);

    /// Entries that exist but cannot be read. They stay on disk until the user clears the history.
    public int UnreadableCount => _unreadable.Count;

    public ClipHistory Load()
    {
        if (vault.LoadJson<Index>(IndexName) is not { } index) return ClipHistory.Empty;
        // A language that was added since then can find more, so all pictures are read again.
        var texts = _languages.Except(index.PictureLanguages ?? []).Any() ? null : index.PictureTexts;
        var entries = new List<ClipEntry>();
        foreach (var id in index.Ids)
        {
            _stored.Add(id);
            try
            {
                if (vault.Load(NameOf(id)) is { } content) entries.Add(Decode(content).WithPictureText(texts?.GetValueOrDefault(id)));
            }
            catch (Exception) { _unreadable.Add(id); }
        }
        // Left over from a crash between an entry and the index.
        var known = index.Ids.Select(NameOf).ToHashSet();
        foreach (var name in vault.List(Folder)) if (!known.Contains(name)) vault.Remove(name);
        return ClipHistory.Restore(entries, index.Pins);
    }

    public void Save(ClipHistory history)
    {
        foreach (var entry in history.Entries)
        {
            if (_stored.Contains(entry.Id)) continue;
            vault.Save(NameOf(entry.Id), Encode(entry));
            _stored.Add(entry.Id);
        }
        List<Guid> ids = [.. history.Entries.Select(e => e.Id), .. _unreadable];
        var texts = history.Entries.Where(e => e.PictureText is not null).ToDictionary(e => e.Id, e => e.PictureText!);
        vault.SaveJson(IndexName, new Index(ids, new(history.Pins), texts, _languages));
        foreach (var id in _stored.Except(ids).ToList())
        {
            vault.Remove(NameOf(id));
            _stored.Remove(id);
        }
    }

    /// The next save deletes the unreadable entries.
    public void ForgetUnreadable() => _unreadable = [];

    private static string NameOf(Guid id) => $"{Folder}/{id}";

    /// Binary, because base64 in JSON makes images a third larger.
    private static byte[] Encode(ClipEntry entry)
    {
        using var stream = new MemoryStream();
        using (var writer = new BinaryWriter(stream, Encoding.UTF8))
        {
            writer.Write(entry.Id.ToByteArray());
            writer.Write(entry.Created.UtcTicks);
            writer.Write(entry.Origin);
            writer.Write(entry.Parts.Count);
            foreach (var part in entry.Parts)
            {
                writer.Write(FormatName.Of(part.Format));
                writer.Write(part.Data.Length);
                writer.Write(part.Data);
            }
            writer.Write(entry.Files.Count);
            foreach (var file in entry.Files) writer.Write(file);
        }
        return stream.ToArray();
    }

    private static ClipEntry Decode(byte[] content)
    {
        using var reader = new BinaryReader(new MemoryStream(content), Encoding.UTF8);
        var id = new Guid(reader.ReadBytes(16));
        var created = new DateTimeOffset(reader.ReadInt64(), TimeSpan.Zero);
        var origin = reader.ReadString();
        var parts = new ClipPart[reader.ReadInt32()];
        for (var i = 0; i < parts.Length; i++) parts[i] = new(FormatName.Parse(reader.ReadString()), reader.ReadBytes(reader.ReadInt32()));
        var files = new string[reader.ReadInt32()];
        for (var i = 0; i < files.Length; i++) files[i] = reader.ReadString();
        return new(id, created, origin, parts, files);
    }
}

/// Names of the formats in the shared clipboard bundle.
internal static class FormatName
{
    public static string Of(ClipFormat format) => format.ToString().ToLowerInvariant();

    public static ClipFormat Parse(string name) =>
        Enum.GetValues<ClipFormat>().Cast<ClipFormat?>().FirstOrDefault(f => Of(f!.Value) == name) ?? throw new InvalidDataException("Unknown clipboard format.");
}
