using System.Text;
using SendCopy.Domain;
using Xunit;

public class HistoryTests
{
    private static readonly DateTimeOffset Now = new(2026, 12, 23, 9, 0, 0, TimeSpan.Zero);
    private static ClipPart Text(string s) => new(ClipFormat.Text, Encoding.UTF8.GetBytes(s));
    private static ClipEntry Clip(string s, string origin = "This PC") => ClipEntry.Content([Text(s)], origin, Now);
    private static ClipHistory History(params string[] texts) => texts.Reverse().Aggregate(ClipHistory.Empty, (h, t) => h.Insert(Clip(t)));
    private static IEnumerable<string> Titles(IEnumerable<ClipEntry> entries) => entries.Select(e => e.Title);

    [Fact]
    public void Kind_follows_the_richest_format()
    {
        var png = new ClipPart(ClipFormat.Png, [1]);
        var html = new ClipPart(ClipFormat.Html, [1]);
        Assert.Equal(ClipKind.Text, Clip("a").Kind);
        Assert.Equal(ClipKind.RichText, ClipEntry.Content([Text("a"), html], "", Now).Kind);
        Assert.Equal(ClipKind.Image, ClipEntry.Content([Text("a"), html, png], "", Now).Kind);
        Assert.Equal("Clipboard image", ClipEntry.Content([png], "", Now).Title);
        Assert.Null(ClipEntry.Content([png], "", Now).PlainText(Now));
        Assert.Equal([Text("a")], ClipEntry.Content([Text("a"), html], "", Now).PlainText(Now)!.Parts);
        var files = ClipEntry.FileList([Path.Combine("x", "a.txt"), Path.Combine("y", "b.txt")], "", Now);
        Assert.Equal((ClipKind.File, "a.txt, b.txt"), (files.Kind, files.Title));
    }

    [Theory]
    [InlineData("a\r\nb\r\n", "a\nb\n", "a\r\nb\r\n")]
    [InlineData("a\nb", "a\nb", "a\r\nb")]
    [InlineData("\nşğ€\r\n\n🎉\n", "\nşğ€\n\n🎉\n", "\r\nşğ€\r\n\r\n🎉\r\n")]
    [InlineData("old\rmac\r", "old\rmac\r", "old\rmac\r")]
    [InlineData("", "", "")]
    public void Line_ends_follow_the_platform(string text, string portable, string windows)
    {
        var data = Encoding.UTF8.GetBytes(text);
        Assert.Equal(portable, Encoding.UTF8.GetString(LineEnds.ToPortable(data)));
        Assert.Equal(windows, Encoding.UTF8.GetString(LineEnds.ToWindows(data)));
        Assert.Equal(windows, Encoding.UTF8.GetString(LineEnds.ToWindows(LineEnds.ToPortable(data))));
    }

    [Fact]
    public void Entry_holds_content_or_files()
    {
        Assert.Throws<ArgumentException>(() => ClipEntry.Content([], "", Now));
        Assert.Throws<ArgumentException>(() => new ClipEntry(Guid.NewGuid(), Now, "", [Text("a")], ["b"]));
        Assert.Throws<ArgumentException>(() => ClipEntry.Content([Text("a"), Text("b")], "", Now));
    }

    [Fact]
    public void Long_text_is_never_cut_inside_a_character()
    {
        Assert.Equal(new string('ğ', 180), Clip("\n  " + new string('ğ', 9000)).Title);
        // The 4096-byte preview ends inside a three-byte character.
        Assert.Empty(History(new string('€', 3000)).View(search: "\uFFFD").Rows);
        Assert.False(char.IsHighSurrogate(Clip("a" + string.Concat(Enumerable.Repeat("😀", 200))).Title[^1]));
    }

    [Fact]
    public void Copying_again_moves_the_item_to_the_top()
    {
        var history = History("a", "b").Insert(Clip("b"));
        Assert.Equal(["b", "a"], Titles(history.Entries));
    }

    [Fact]
    public void Pinned_item_keeps_its_slot()
    {
        var history = History("a", "b", "c");
        var first = history.Entries[0].Id;
        history = history.Pin(first, 0);
        for (var i = 0; i < 12; i++) history = history.Insert(Clip($"new {i}"));
        var view = history.View();
        Assert.Equal(["a", "new 11", "new 10"], Titles(view.Rows.Take(3)));
        Assert.Equal((0, 1, 9), (view.Slots[first], view.Slots[view.Rows[1].Id], view.Slots.Count));
        // A filter does not give the hidden pin's slot away.
        Assert.Equal([1], history.View(search: "new 3").Slots.Values);

        history = history.Insert(Clip("a"));
        Assert.NotEqual(first, history.Entries[0].Id);
        Assert.Equal(0, history.SlotOf(history.Entries[0].Id));
    }

    [Fact]
    public void Limits_apply_to_unpinned_items_only()
    {
        var history = History("pinned");
        history = history.Pin(history.Entries[0].Id);
        for (var i = 0; i < 600; i++) history = history.Insert(Clip($"{i}"));
        Assert.Equal(ClipHistory.MaxEntries + 1, history.Entries.Count);
        Assert.Contains("pinned", Titles(history.Entries));

        var full = ClipHistory.Empty;
        ClipEntry Block(int i) => ClipEntry.Content([new(ClipFormat.Text, Enumerable.Repeat((byte)(65 + i), (int)ClipHistory.MaxBytes / 4).ToArray())], "", Now);
        for (var i = 0; i < 5; i++) full = full.Insert(Block(i));
        Assert.Equal(4, full.Entries.Count);
        foreach (var entry in full.Entries) full = full.Pin(entry.Id);
        Assert.Equal(6, full.Insert(Clip("new")).Insert(Clip("newer")).Entries.Count);
    }

    [Fact]
    public void Nine_pins_are_the_maximum()
    {
        var history = History([.. Enumerable.Range(0, 10).Select(i => $"{i}")]);
        foreach (var entry in history.Entries) history = history.Pin(entry.Id);
        Assert.Equal(ClipHistory.SlotCount, history.Pins.Count);
        Assert.Same(history, history.Pin(history.Entries[9].Id));
        // A taken slot is not given to another item.
        var free = history.Unpin(history.Entries[0].Id);
        Assert.Same(free, free.Pin(history.Entries[9].Id, 5));
        Assert.Equal(0, free.Pin(history.Entries[9].Id).SlotOf(history.Entries[9].Id));
    }

    [Fact]
    public void Clearing_and_ageing_keep_pinned_items()
    {
        var history = History("a", "b");
        history = history.Pin(history.Entries[1].Id);
        Assert.Same(history, history.RemoveOlderThan(Now));
        Assert.Equal(["b"], Titles(history.RemoveOlderThan(Now.AddSeconds(1)).Entries));
        Assert.Equal(["b"], Titles(history.Clear().Entries));
        Assert.Empty(history.Remove(history.Entries[1].Id).Pins);
    }

    [Fact]
    public void Restoring_drops_invalid_pins()
    {
        var entry = Clip("a");
        var history = ClipHistory.Restore([entry], new Dictionary<int, Guid> { [1] = entry.Id, [2] = Guid.NewGuid(), [9] = entry.Id });
        Assert.Equal(1, history.SlotOf(entry.Id));
        Assert.Single(history.Pins);
    }

    [Theory]
    [InlineData("ISPARTA", "ısparta")]
    [InlineData("İstanbul", "istanbul")]
    [InlineData("FILE", "file")]
    [InlineData("file", "FILE")]
    [InlineData("Ağrı", "AĞRI")]
    public void Search_ignores_case_also_in_Turkish(string text, string search) => Assert.Single(History(text).View(search: search).Rows);

    [Fact]
    public void Search_covers_origin_and_kind()
    {
        var history = History("a").Insert(Clip("b", "iPhone"));
        Assert.Equal(["b"], Titles(history.View(search: "iphone").Rows));
        Assert.Empty(history.View(ClipKind.Image).Rows);
        Assert.Equal(2, history.View(ClipKind.Text).Rows.Count);
    }

    [Fact]
    public void Search_finds_the_text_in_a_picture()
    {
        var picture = ClipEntry.Content([new(ClipFormat.Png, [1])], "Phone", Now);
        var history = History("a").Insert(picture);
        Assert.True(history.Entries[0].NeedsReading);
        Assert.Empty(history.View(search: "invoice").Rows);

        var read = history.Pin(picture.Id, 3).SetPictureText(picture, "INVOICE\nIşık");
        Assert.Equal([picture.Id], read.View(search: "invoice").Rows.Select(e => e.Id));
        Assert.Equal([picture.Id], read.View(search: "ışık").Rows.Select(e => e.Id));
        Assert.Equal([picture.Id], read.View(search: "phone").Rows.Select(e => e.Id));
        Assert.Equal(("Clipboard image", false, 3), (read.Entries[0].Title, read.Entries[0].NeedsReading, read.SlotOf(picture.Id)));
        Assert.False(read.SetPictureText(picture, "").Entries[0].NeedsReading);
        // The older history stays as it was.
        Assert.True(history.Entries[0].NeedsReading);
        Assert.Same(read, read.SetPictureText(ClipEntry.Content([new(ClipFormat.Png, [2])], "", Now), "x"));
    }

    [Fact]
    public void Same_picture_keeps_its_text()
    {
        ClipEntry Picture(byte value) => ClipEntry.Content([new(ClipFormat.Png, [value])], "", Now);
        var first = Picture(1);
        var history = ClipHistory.Empty.Insert(first).SetPictureText(first, "hello").Insert(Picture(2)).Insert(Picture(1));
        Assert.Equal(["hello", null], history.Entries.Select(e => e.PictureText));
        Assert.Equal(ClipEntry.MaxPictureText, Picture(3).WithPictureText(new('x', 20_000)).PictureText!.Length);
        Assert.False(Clip("a").NeedsReading);
    }
}
