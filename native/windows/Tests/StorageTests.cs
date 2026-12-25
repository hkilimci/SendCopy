using System.Security.Cryptography;
using System.Text;
using SendCopy.Domain;
using SendCopy.Session;
using Xunit;

public class StorageTests : IDisposable
{
    private readonly TempFolder _folder = new();
    private readonly MemorySecrets _secrets = new();
    private Vault Open() => Vault.Open(_folder.Root, _secrets);
    private string[] EntryFiles() => Directory.GetFiles(_folder["entries"]);
    public void Dispose() => _folder.Dispose();

    [Fact]
    public void Files_are_encrypted_and_bound_to_their_name()
    {
        var secret = Encoding.UTF8.GetBytes("private clipboard ✓");
        Open().Save("a", secret);
        Assert.Equal(secret, Open().Load("a"));
        Assert.Null(Open().Load("missing"));
        var file = File.ReadAllBytes(_folder["a.enc"]);
        Assert.True(file.AsSpan().IndexOf(secret) < 0);

        File.Copy(_folder["a.enc"], _folder["b.enc"]);
        Assert.ThrowsAny<CryptographicException>(() => Open().Load("b"));
        file[^1] ^= 1;
        File.WriteAllBytes(_folder["a.enc"], file);
        Assert.ThrowsAny<CryptographicException>(() => Open().Load("a"));
    }

    [Fact]
    public void Missing_key_never_replaces_existing_data()
    {
        Open().Save("a", [1]);
        _secrets.Values.Clear();
        Assert.Throws<InvalidDataException>(Open);
        Assert.Empty(_secrets.Values);
    }

    [Fact]
    public void Identity_is_created_once()
    {
        var seed = RandomNumberGenerator.GetBytes(32);
        var identity = DeviceIdentity.LoadOrCreate(_secrets, () => seed);
        var again = DeviceIdentity.LoadOrCreate(_secrets, () => throw new InvalidOperationException());
        Assert.Equal(identity.Id, again.Id);
        Assert.Equal(seed, again.Seed);
        _secrets.Write("identity", "{\"Id\":\"x\",\"Seed\":\"\"}"u8.ToArray());
        Assert.Throws<InvalidDataException>(() => DeviceIdentity.LoadOrCreate(_secrets, () => seed));
    }

    [Fact]
    public void Only_work_folders_are_deleted()
    {
        var vault = Open();
        var own = _folder.Write(TransferJob.BundleName, "a file of the user");
        vault.RemoveWorkFolder(own);
        Assert.True(File.Exists(own));

        var (used, unused) = (Path.Combine(vault.CreateWorkFolder(TransferJob.NewId()), "x"), Path.Combine(vault.CreateWorkFolder(TransferJob.NewId()), "x"));
        vault.RemoveUnusedWorkFolders([used, own]);
        Assert.Equal((true, false), (Directory.Exists(Path.GetDirectoryName(used)), Directory.Exists(Path.GetDirectoryName(unused))));
        vault.RemoveWorkFolder(used);
        Assert.False(Directory.Exists(Path.GetDirectoryName(used)));
        Assert.Throws<FormatException>(() => vault.CreateWorkFolder("../x"));
    }

    [Fact]
    public void History_returns_with_order_content_and_pins()
    {
        var rich = ClipEntry.Content([Make.Text("a"), new(ClipFormat.Html, "<b>a</b>"u8.ToArray()), new(ClipFormat.Png, [1, 2]), new(ClipFormat.Rtf, [3])], "Phone", DateTimeOffset.UtcNow);
        var history = ClipHistory.Empty.Insert(Make.Clip("old")).Insert(rich).Insert(ClipEntry.FileList(["x", "y"], "This PC", DateTimeOffset.UtcNow));
        history = history.Pin(rich.Id, 4);
        new HistoryStore(Open()).Save(history);

        var loaded = new HistoryStore(Open()).Load();
        Assert.Equal(history.Entries.Select(e => (e.Id, e.Created, e.Origin, e.Title)), loaded.Entries.Select(e => (e.Id, e.Created, e.Origin, e.Title)));
        Assert.All(history.Entries.Zip(loaded.Entries), pair => Assert.True(pair.First.HasSameContent(pair.Second)));
        Assert.Equal(4, loaded.SlotOf(rich.Id));
        Assert.All(EntryFiles(), file => Assert.True(File.ReadAllBytes(file).AsSpan().IndexOf("<b>"u8) < 0));
    }

    [Fact]
    public void Picture_text_returns_and_older_data_has_none()
    {
        ClipEntry Picture(byte value) => ClipEntry.Content([new(ClipFormat.Png, [value])], "This PC", DateTimeOffset.UtcNow);
        ClipEntry read = Picture(1), empty = Picture(2), open = Picture(3);
        var history = ClipHistory.Empty.Insert(read).Insert(empty).Insert(open).SetPictureText(read, "Fatura 42").SetPictureText(empty, "");
        new HistoryStore(Open(), ["tr", "en-US"]).Save(history);
        Assert.Equal([null, "", "Fatura 42"], new HistoryStore(Open(), ["en-US"]).Load().Entries.Select(e => e.PictureText));
        // A new language can find more, so all pictures are read again.
        Assert.All(new HistoryStore(Open(), ["tr", "en-US", "de-DE"]).Load().Entries, e => Assert.True(e.NeedsReading));

        // An older version saved only the order and the pins.
        Open().SaveJson("index", new { Ids = history.Entries.Select(e => e.Id), Pins = new Dictionary<int, Guid> { [2] = read.Id } });
        var old = new HistoryStore(Open(), ["tr"]).Load();
        Assert.Equal((3, 2), (old.Entries.Count(e => e.NeedsReading), old.SlotOf(read.Id)));
    }

    [Fact]
    public void Deleted_and_orphaned_entries_leave_the_disk()
    {
        var store = new HistoryStore(Open());
        var history = ClipHistory.Empty.Insert(Make.Clip("a")).Insert(Make.Clip("b"));
        store.Save(history);
        store.Save(history.Remove(history.Entries[0].Id));
        Assert.Single(EntryFiles());
        Open().Save($"entries/{Guid.NewGuid()}", [1]);
        new HistoryStore(Open()).Load();
        Assert.Single(EntryFiles());
    }

    [Fact]
    public void Unreadable_entry_stays_until_the_user_clears()
    {
        var history = ClipHistory.Empty.Insert(Make.Clip("a")).Insert(Make.Clip("b"));
        new HistoryStore(Open()).Save(history);
        File.WriteAllText(_folder[Path.Combine("entries", history.Entries[0].Id + ".enc")], "broken");

        var store = new HistoryStore(Open());
        var loaded = store.Load().Insert(Make.Clip("c"));
        store.Save(loaded);
        Assert.Equal(["c", "a"], loaded.Entries.Select(e => e.Title));
        store = new HistoryStore(Open());
        store.Load();
        Assert.Equal((1, 3), (store.UnreadableCount, EntryFiles().Length));
        store.ForgetUnreadable();
        store.Save(ClipHistory.Empty);
        Assert.Empty(EntryFiles());
    }

    [Fact]
    public void Transfers_return_with_every_field()
    {
        var job = new TransferJob
        {
            Id = "1", Server = "s", Direction = TransferDirection.Receive, Path = "p", Name = "n", PeerId = "x", PeerName = "X",
            Route = TransferRoute.OneTime, OneTimeCode = "123456", Offer = "{}", IsSaved = true, Problem = "why",
        };
        Open().SaveJson("transfers", new[] { job });
        Assert.Equal([job], Open().LoadJson<List<TransferJob>>("transfers")!);
    }

    [Theory]
    [InlineData(" https://Relay.example.com/ ", "https://relay.example.com")]
    [InlineData("https://relay.example.com:443/path/", "https://relay.example.com/path")]
    [InlineData("http://localhost:3000", "http://localhost:3000")]
    [InlineData("ws://127.0.0.1:3000/", "ws://127.0.0.1:3000")]
    [InlineData("http://[::1]:3000", "http://[::1]:3000")]
    [InlineData("https://relay.sendcopy.cc/", RelayAddress.SendCopy)]
    [InlineData("http://relay.example.com", null)]
    [InlineData("https://user:secret@relay.example.com", null)]
    [InlineData("ftp://localhost", null)]
    [InlineData("file:///etc/passwd", null)]
    [InlineData("relay.example.com", null)]
    [InlineData("", null)]
    public void Relay_address_needs_TLS(string input, string? expected) => Assert.Equal(expected, RelayAddress.Normalize(input));
}
