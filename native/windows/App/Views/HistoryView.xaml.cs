using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendCopy.Presentation;

namespace SendCopy.App.Views;

/// The history with a preview of the selected item.
public sealed partial class HistoryView : UserControl
{
    public HistoryView()
    {
        InitializeComponent();
        Pane.List = Model.Library;
        Pane.Chosen += entry => _ = Model.CopyAsync(entry);
        Model.Library.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(HistoryList.Selected)) ShowDetails();
        };
        ShowDetails();
    }

    public AppModel Model => App.Model;

    private void ShowDetails()
    {
        var entry = Model.Library.Selected?.Entry;
        Details.Visibility = entry is null ? Visibility.Collapsed : Visibility.Visible;
        ShowFileButton.Visibility = entry?.Files.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        CreatedText.Text = entry?.Created.ToLocalTime().ToString("g") ?? "";
    }

    private void OnPause(object sender, RoutedEventArgs e) => Model.TogglePause();

    private async void OnClear(object sender, RoutedEventArgs e)
    {
        if (await Look.ConfirmAsync(this, "Clear the clipboard history?", "This deletes the history on this PC. Pinned items and the current clipboard stay.", "Clear")) Model.ClearHistory();
    }

    private void OnShowFile(object sender, RoutedEventArgs e)
    {
        // A path cannot contain quotes, so it cannot add other arguments.
        if (Model.Library.Selected?.Entry.Files.FirstOrDefault() is { } file) Process.Start("explorer.exe", $"/select,\"{file}\"");
    }

    private void OnDelete(object sender, RoutedEventArgs e)
    {
        if (Model.Library.Selected is { } row) Model.Delete(row.Entry);
    }

    private void OnSendMenu(object? sender, object e)
    {
        if (Model.Library.Selected is { } row) Look.FillSendMenu(((MenuFlyout)sender!).Items, row.Entry);
    }

    private void OnCopy(object sender, RoutedEventArgs e)
    {
        if (Model.Library.Selected is { } row) _ = Model.CopyAsync(row.Entry);
    }
}
