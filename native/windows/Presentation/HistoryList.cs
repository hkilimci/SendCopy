using System.Collections.ObjectModel;
using SendCopy.Domain;

namespace SendCopy.Presentation;

/// One item of a history list.
public sealed class ClipRow(ClipEntry entry) : Observable
{
    private int? _slot;
    private bool _isPinned;
    private string _age = "";

    public ClipEntry Entry => entry;
    public string Title => entry.Title;
    /// Screen readers say this for the row.
    public override string ToString() => Title;
    public string Detail => $"{Texts.Kind(entry.Kind)} · {entry.Origin}";
    public string Age { get => _age; private set => Set(ref _age, value); }
    /// 0-based number for Ctrl+1 to Ctrl+9.
    public int? Slot => _slot;
    public bool IsNumbered => _slot is not null;
    public string SlotText => _slot is { } slot ? $"Ctrl+{slot + 1}" : "";
    public bool IsPinned { get => _isPinned; private set { if (Set(ref _isPinned, value)) Raise(nameof(PinLabel)); } }
    public string PinLabel => _isPinned ? "Unpin" : "Pin";

    internal void Update(int? slot, bool pinned, DateTimeOffset now)
    {
        if (Set(ref _slot, slot, nameof(Slot)))
        {
            Raise(nameof(IsNumbered));
            Raise(nameof(SlotText));
        }
        IsPinned = pinned;
        UpdateAge(now);
    }

    internal void UpdateAge(DateTimeOffset now) => Age = Texts.Age(now - entry.Created);
}

public sealed record HistoryFilter(string Name, ClipKind? Kind);

/// Search, filter and selection of one history list. The panel and the main window each have their own.
public sealed class HistoryList(TimeProvider time) : Observable
{
    public static readonly IReadOnlyList<HistoryFilter> Filters =
        [new("All", null), .. new[] { ClipKind.Text, ClipKind.Image, ClipKind.RichText, ClipKind.File }.Select(k => new HistoryFilter(Texts.Kind(k), k))];

    private ClipHistory _history = ClipHistory.Empty;
    private string _search = "";
    private HistoryFilter _filter = Filters[0];
    private ClipRow? _selected;

    public ObservableCollection<ClipRow> Rows { get; } = [];
    public bool IsEmpty => Rows.Count == 0;
    public string EmptyText => _history.Entries.IsEmpty ? "Copy text, an image or a file to start." : "No matches";
    public string CountText => Rows.Count == 1 ? "1 item" : $"{Rows.Count} items";

    public string Search
    {
        get => _search;
        set { if (Set(ref _search, value)) Refresh(); }
    }

    public HistoryFilter Filter
    {
        get => _filter;
        // A list control can report "nothing" for a moment while it changes its selection.
        set { if (value is not null && Set(ref _filter, value)) Refresh(); }
    }

    public ClipRow? Selected
    {
        get => _selected;
        set => Set(ref _selected, value);
    }

    public void Reset()
    {
        (Search, Filter) = ("", Filters[0]);
        Selected = Rows.FirstOrDefault();
    }

    public void Move(int step)
    {
        if (Rows.Count == 0) return;
        var index = Selected is null ? 0 : Rows.IndexOf(Selected) + step;
        Selected = Rows[Math.Clamp(index, 0, Rows.Count - 1)];
    }

    /// The item of Ctrl+1 to Ctrl+9. A pinned item keeps its number also when the filter hides it.
    public ClipEntry? AtSlot(int slot) => _history.Pins.TryGetValue(slot, out var pinned)
        ? _history.Entries.Find(e => e.Id == pinned)
        : Rows.FirstOrDefault(r => r.Slot == slot)?.Entry;

    internal void Update(ClipHistory history)
    {
        if (ReferenceEquals(history, _history)) return;
        _history = history;
        Refresh();
    }

    internal void UpdateAges()
    {
        var now = time.GetUtcNow();
        foreach (var row in Rows) row.UpdateAge(now);
    }

    private void Refresh()
    {
        var (selected, now) = (Selected, time.GetUtcNow());
        var index = selected is null ? -1 : Rows.IndexOf(selected);
        var view = _history.View(Filter.Kind, Search.Trim());
        Rows.Sync(view.Rows, r => r.Entry.Id, e => e.Id, e => new(e),
            (row, entry) => row.Update(view.Slots.TryGetValue(entry.Id, out var slot) ? slot : null, _history.SlotOf(entry.Id) is not null, now));
        // After a deletion the next item is selected, so that the user can go on from there.
        var isDeleted = selected is not null && !_history.Entries.Exists(e => e.Id == selected.Entry.Id);
        Selected = selected is not null && Rows.Contains(selected) ? selected
            : isDeleted && index >= 0 && Rows.Count > 0 ? Rows[Math.Min(index, Rows.Count - 1)] : Rows.FirstOrDefault();
        Raise(nameof(IsEmpty));
        Raise(nameof(EmptyText));
        Raise(nameof(CountText));
    }
}
