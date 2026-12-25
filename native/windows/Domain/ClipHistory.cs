using System.Collections.Immutable;

namespace SendCopy.Domain;

/// Rows of one history list, and the 0-based quick paste slot of each numbered row.
public sealed record HistoryView(IReadOnlyList<ClipEntry> Rows, IReadOnlyDictionary<Guid, int> Slots);

/// Copied items, newest first. Each change returns a new history, so a snapshot can be
/// saved on another thread. A call that changes nothing returns the same instance.
public sealed class ClipHistory
{
    public const long MaxBytes = 32 * 1024 * 1024;
    public const int MaxEntries = 500;
    /// Ctrl+1 to Ctrl+9.
    public const int SlotCount = 9;

    public static readonly ClipHistory Empty = new([], ImmutableDictionary<int, Guid>.Empty);

    public ImmutableList<ClipEntry> Entries { get; }
    /// Items that keep their slot. Keys are 0-based.
    public ImmutableDictionary<int, Guid> Pins { get; }

    private ClipHistory(ImmutableList<ClipEntry> entries, ImmutableDictionary<int, Guid> pins) => (Entries, Pins) = (entries, pins);

    /// Restores a saved history. Pins of items that are gone are dropped.
    public static ClipHistory Restore(IEnumerable<ClipEntry> entries, IEnumerable<KeyValuePair<int, Guid>> pins)
    {
        var list = entries.ToImmutableList();
        var ids = list.Select(e => e.Id).ToHashSet();
        return new(list, pins.Where(p => IsSlot(p.Key) && ids.Contains(p.Value)).DistinctBy(p => p.Value).ToImmutableDictionary());
    }

    public int? SlotOf(Guid id)
    {
        foreach (var (slot, pinned) in Pins) if (pinned == id) return slot;
        return null;
    }

    public ClipHistory Insert(ClipEntry entry)
    {
        if (entry.Size > MaxBytes) return this;
        // The same picture has the same text.
        if (entry.NeedsReading) entry = entry.WithPictureText(Entries.Find(entry.HasSameContent)?.PictureText);
        var pins = Pins;
        // Copying a pinned item again replaces the entry, so its pin moves to the new one.
        foreach (var old in Entries.Where(entry.HasSameContent))
            if (SlotOf(old.Id) is { } slot) pins = pins.SetItem(slot, entry.Id);
        // Pinned items do not use up the limits. Otherwise full pins would push out every new item.
        var pinned = pins.Values.ToHashSet();
        int count = 0;
        long bytes = 0;
        var kept = Entries.Where(e => !e.HasSameContent(entry)).Prepend(entry)
            .Where(e => pinned.Contains(e.Id) || (++count <= MaxEntries && (bytes += e.Size) <= MaxBytes));
        return new(kept.ToImmutableList(), pins);
    }

    /// Pins to `slot`, or to the first free one. Changes nothing when the slot is taken.
    public ClipHistory Pin(Guid id, int? slot = null)
    {
        if (SlotOf(id) is not null || Entries.All(e => e.Id != id)) return this;
        var target = slot ?? FreeSlots().DefaultIfEmpty(-1).First();
        return IsSlot(target) && !Pins.ContainsKey(target) ? new(Entries, Pins.Add(target, id)) : this;
    }

    /// Changes nothing when the picture is gone. The user may have copied it again meanwhile, so the content decides.
    public ClipHistory SetPictureText(ClipEntry picture, string text) =>
        Entries.Find(picture.HasSameContent) is { } entry ? new(Entries.Replace(entry, entry.WithPictureText(text)), Pins) : this;

    public ClipHistory Unpin(Guid id) => SlotOf(id) is { } slot ? new(Entries, Pins.Remove(slot)) : this;

    public ClipHistory Remove(Guid id) => Keep(Unpin(id).Pins, e => e.Id != id);

    /// Deletes unpinned items that were copied before `limit`.
    public ClipHistory RemoveOlderThan(DateTimeOffset limit) => Keep(Pins, e => e.Created >= limit || SlotOf(e.Id) is not null);

    /// Pinned items stay until they are unpinned or deleted.
    public ClipHistory Clear() => Keep(Pins, e => SlotOf(e.Id) is not null);

    /// Filters the list and numbers its rows. A pinned slot always belongs to its item, also when a filter hides it.
    public HistoryView View(ClipKind? kind = null, string search = "")
    {
        var folded = SearchText.Fold(search);
        var free = new Queue<int>(FreeSlots());
        var slots = new Dictionary<Guid, int>();
        var rest = new List<ClipEntry>();
        var numbered = new SortedList<int, ClipEntry>();
        foreach (var entry in Entries)
        {
            if ((kind is not null && entry.Kind != kind) || !entry.Matches(folded)) continue;
            if ((SlotOf(entry.Id) ?? (free.TryDequeue(out var next) ? next : null)) is { } slot)
            {
                slots[entry.Id] = slot;
                numbered.Add(slot, entry);
            }
            else rest.Add(entry);
        }
        return new([.. numbered.Values, .. rest], slots);
    }

    private ClipHistory Keep(ImmutableDictionary<int, Guid> pins, Predicate<ClipEntry> keep)
    {
        var entries = Entries.RemoveAll(e => !keep(e));
        return entries.Count == Entries.Count ? this : new(entries, pins);
    }

    private IEnumerable<int> FreeSlots() => Enumerable.Range(0, SlotCount).Where(slot => !Pins.ContainsKey(slot));

    private static bool IsSlot(int slot) => slot is >= 0 and < SlotCount;
}
