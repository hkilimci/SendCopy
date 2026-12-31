using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.Windows.Storage.Pickers;
using SendCopy.Presentation;
using Windows.System;

namespace SendCopy.App.Views;

/// Incoming content, one-time codes and all transfers.
public sealed partial class TransfersView : UserControl
{
    public TransfersView() => InitializeComponent();

    public AppModel Model => App.Model;

    private void OnShareLatest(object sender, RoutedEventArgs e)
    {
        if (Model.Latest is { } entry) _ = Model.Transfers.ShareAsync(entry);
        else Model.Activity.Note("The history is empty.");
    }

    private async void OnShareFile(object sender, RoutedEventArgs e)
    {
        if (await new FileOpenPicker(XamlRoot.ContentIslandEnvironment.AppWindowId).PickSingleFileAsync() is { } file) await Model.ShareFileAsync(file.Path);
    }

    private void OnCancelShare(object sender, RoutedEventArgs e) => Model.Transfers.CancelShare();
    private void OnEnterCode(object sender, RoutedEventArgs e) => _ = Model.Transfers.EnterCodeAsync();

    private void OnCodeKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter) _ = Model.Transfers.EnterCodeAsync();
    }

    private void OnRetryAll(object sender, RoutedEventArgs e) => Model.Transfers.RetryAll();

    private async void OnDiscardAll(object sender, RoutedEventArgs e)
    {
        // Another transfer can stop while the question is open.
        var stopped = Model.Transfers.Stopped;
        if (await Look.ConfirmAsync(this, $"Discard {stopped.Count} stopped transfers?", "They also end on the other devices. Parts that already arrived are deleted.", "Discard"))
            Model.Transfers.DiscardStopped(stopped);
    }

    private void OnClearRecent(object sender, RoutedEventArgs e) => Model.Transfers.ClearRecent();

    private async void OnChooseFolder(object sender, RoutedEventArgs e)
    {
        if (await new FolderPicker(XamlRoot.ContentIslandEnvironment.AppWindowId).PickSingleFolderAsync() is { } folder) Model.SetReceiveFolder(folder.Path);
    }

    private void OnOpenFolder(object sender, RoutedEventArgs e) => Model.Activity.Try(() => Process.Start(new ProcessStartInfo(Model.ReceiveFolder) { UseShellExecute = true })?.Dispose());
}
