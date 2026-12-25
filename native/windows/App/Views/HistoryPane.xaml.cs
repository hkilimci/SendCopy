using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using SendCopy.Domain;
using SendCopy.Platform;
using SendCopy.Presentation;
using Windows.System;

namespace SendCopy.App.Views;

/// Search, filter and list of the history. The panel and the main window use it.
public sealed partial class HistoryPane : UserControl
{
    private HistoryList _list = null!;

    public HistoryPane()
    {
        InitializeComponent();
        foreach (var filter in HistoryList.Filters) Filters.Items.Add(new SelectorBarItem { Text = filter.Name, Tag = filter });
    }

    /// Set it before the control is shown.
    public HistoryList List
    {
        get => _list;
        set
        {
            _list = value;
            value.PropertyChanged += OnListChanged;
            ShowFilter();
        }
    }

    /// The user double-clicked an item.
    public event Action<ClipEntry>? Chosen;
    /// The user wants to paste an item, with or without formatting.
    public event Action<ClipEntry, bool>? PasteRequested;
    public Func<bool> CanPaste { get; set; } = () => false;

    public void Focus()
    {
        SearchBox.Focus(FocusState.Programmatic);
        SearchBox.SelectAll();
    }

    private void OnListChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(HistoryList.Filter)) ShowFilter();
    }

    private void ShowFilter() => Filters.SelectedItem = Filters.Items.First(i => List.Filter.Equals(i.Tag));

    private void OnFilterChanged(SelectorBar sender, SelectorBarSelectionChangedEventArgs args)
    {
        if (_list is not null && sender.SelectedItem?.Tag is HistoryFilter filter) List.Filter = filter;
    }

    private void OnSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (Items.SelectedItem is { } item) Items.ScrollIntoView(item);
    }

    private void OnPin(object sender, RoutedEventArgs e) => App.Model.TogglePin((ClipRow)((Button)sender).Tag);

    private void OnDoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (RowOf(e.OriginalSource) is { } row) Chosen?.Invoke(row.Entry);
    }

    /// The panel handles the key itself, because its search field keeps the focus.
    private void OnListKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != VirtualKey.Delete || Keyboard.Modifiers != KeyModifiers.None || List.Selected is not { } row) return;
        e.Handled = true;
        // A key that stays down must not empty the history.
        if (e.KeyStatus.WasKeyDown) return;
        App.Model.Delete(row.Entry);
        // The deleted row had the focus. The next one gets it, so that the keyboard still works in the list.
        Items.UpdateLayout();
        if (List.Selected is { } next && Items.ContainerFromItem(next) is Control container) container.Focus(FocusState.Keyboard);
    }

    /// Right-click, or the menu key for the selected item.
    private void OnContextRequested(UIElement sender, ContextRequestedEventArgs e)
    {
        if ((RowOf(e.OriginalSource) ?? List.Selected) is not { } row) return;
        List.Selected = row;
        var (model, entry, menu) = (App.Model, row.Entry, new MenuFlyout());
        if (CanPaste())
        {
            menu.Items.Add(Look.Item("Paste", () => PasteRequested?.Invoke(entry, false)));
            if (entry.Part(ClipFormat.Text) is not null) menu.Items.Add(Look.Item("Paste as plain text", () => PasteRequested?.Invoke(entry, true)));
        }
        menu.Items.Add(Look.Item("Copy", () => _ = model.CopyAsync(entry)));
        if (entry.Kind != ClipKind.Text && entry.Part(ClipFormat.Text) is not null) menu.Items.Add(Look.Item("Copy as plain text", () => _ = model.CopyAsync(entry, plain: true)));
        var send = new MenuFlyoutSubItem { Text = "Send", IsEnabled = model.Devices.IsOnline };
        Look.FillSendMenu(send.Items, entry);
        menu.Items.Add(send);
        menu.Items.Add(Look.Item(row.PinLabel, () => model.TogglePin(row)));
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(Look.Item("Delete", () => model.Delete(entry)));
        if (e.TryGetPosition(Items, out var point)) menu.ShowAt(Items, point);
        else menu.ShowAt((FrameworkElement?)Items.ContainerFromItem(row) ?? Items);
        e.Handled = true;
    }

    private static ClipRow? RowOf(object source) => (source as FrameworkElement)?.DataContext as ClipRow ?? (source as ListViewItem)?.Content as ClipRow;
}
