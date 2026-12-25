using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace SendCopy.Presentation;

/// State that a view shows and follows.
public abstract class Observable : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;

    protected void Raise([CallerMemberName] string? name = null) => PropertyChanged?.Invoke(this, new(name));

    protected bool Set<T>(ref T field, T value, [CallerMemberName] string? name = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return false;
        field = value;
        Raise(name);
        return true;
    }
}

internal static class RowSync
{
    /// Makes `rows` show `items` with the fewest changes, so that a list keeps its scroll position and selection.
    public static void Sync<TRow, TItem, TKey>(this ObservableCollection<TRow> rows, IReadOnlyList<TItem> items,
        Func<TRow, TKey> rowKey, Func<TItem, TKey> itemKey, Func<TItem, TRow> create, Action<TRow, TItem> update) where TKey : notnull
    {
        var wanted = items.Select(itemKey).ToHashSet();
        for (var i = rows.Count - 1; i >= 0; i--) if (!wanted.Contains(rowKey(rows[i]))) rows.RemoveAt(i);
        for (var i = 0; i < items.Count; i++)
        {
            var key = itemKey(items[i]);
            var found = i;
            while (found < rows.Count && !rowKey(rows[found]).Equals(key)) found++;
            if (found == rows.Count) rows.Insert(i, create(items[i]));
            else if (found != i) rows.Move(found, i);
            update(rows[i], items[i]);
        }
    }
}
