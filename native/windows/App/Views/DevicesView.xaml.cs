using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.Windows.Storage.Pickers;
using SendCopy.Domain;
using SendCopy.Presentation;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace SendCopy.App.Views;

/// The group of this PC, its devices, and the known devices outside of it.
public sealed partial class DevicesView : UserControl
{
    public DevicesView() => InitializeComponent();

    public AppModel Model => App.Model;

    private static T RowOf<T>(object element) => (T)((FrameworkElement)element).Tag;

    /// The device of a row, in the group or a known one. Null when it can receive nothing now.
    private static Peer? ReceiverOf(object element) => RowOf<object>(element) switch
    {
        PeerRow { IsOnline: true } row => row.Peer,
        KnownRow { IsOnline: true } row => row.Device.Peer,
        _ => null,
    };

    private void OnOpenSettings(object sender, RoutedEventArgs e) => App.ShowMain(Section.Settings);
    private void OnCreateGroup(object sender, RoutedEventArgs e) => _ = Model.Devices.CreateGroupAsync();
    private void OnJoin(object sender, RoutedEventArgs e) => _ = Model.Devices.JoinGroupAsync();

    /// The window stays until the user closes it or a device has joined.
    private async void OnAddDevice(object sender, RoutedEventArgs e)
    {
        if (!await Model.Devices.ShowCodeAsync()) return;
        var dialog = new ContentDialog { Title = "Add a device", Content = new GroupCodeView(), CloseButtonText = "Done" };
        void OnChanged(object? model, PropertyChangedEventArgs change)
        {
            if (change.PropertyName == nameof(DevicesModel.HasCode) && !Model.Devices.HasCode) dialog.Hide();
        }
        Model.Devices.PropertyChanged += OnChanged;
        try { await Look.ShowAsync(this, dialog); }
        finally
        {
            Model.Devices.PropertyChanged -= OnChanged;
            Model.Devices.HideCode();
        }
    }

    private async void OnLeave(object sender, RoutedEventArgs e)
    {
        var text = Model.Devices.HasNoPeers
            ? "No other device is in this group, so it ends."
            : "To come back, this PC has to join it again like a new device.";
        if (!await Look.ConfirmAsync(this, "Leave this group?", text, "Leave") || await Model.Devices.LeaveGroupAsync()) return;
        // The group can be gone, although the answer got lost.
        if (Model.Devices.HasGroup && await Look.ConfirmAsync(this, "Forget this group?", "The relay did not answer. Forget the group only on this device?", "Forget"))
            await Model.Devices.ForgetGroupAsync();
    }

    private async void OnForgetGroup(object sender, RoutedEventArgs e)
    {
        const string Text = "This works without the relay. The other devices show this PC until one of them removes it.";
        if (await Look.ConfirmAsync(this, "Forget this group?", Text, "Forget")) await Model.Devices.ForgetGroupAsync();
    }

    private async void OnRemove(object sender, RoutedEventArgs e)
    {
        var peer = RowOf<PeerRow>(sender);
        const string Text = "It leaves the group and its open transfers end. To come back, it has to join again like a new device.";
        if (await Look.ConfirmAsync(this, $"Remove {peer.Name}?", Text, "Remove")) await Model.Devices.RemoveAsync(peer);
    }

    private async void OnSendFiles(object sender, RoutedEventArgs e)
    {
        if (ReceiverOf(sender) is not { } peer) return;
        if (Model.HasSelectedFiles)
        {
            await Model.SendSelectedFilesAsync(peer);
            return;
        }
        var files = await new FileOpenPicker(XamlRoot.ContentIslandEnvironment.AppWindowId).PickMultipleFilesAsync();
        await Model.SendFilesAsync(files.Select(f => f.Path).ToList(), peer);
    }

    /// This PC cannot send to the other device now, but a code always works. The page of the transfers shows it.
    private async void OnSendWithCode(object sender, RoutedEventArgs e)
    {
        if (Model.Transfers.CanShare)
        {
            if (Model.HasSelectedFiles) await Model.ShareSelectedFilesAsync();
            else if (await new FileOpenPicker(XamlRoot.ContentIslandEnvironment.AppWindowId).PickSingleFileAsync() is { } file) await Model.ShareFileAsync(file.Path);
            else return;
        }
        App.ShowMain(Section.Transfers);
    }

    private void OnClearSelectedFiles(object sender, RoutedEventArgs e) => Model.ClearSelectedFiles();

    private void OnDragOver(object sender, DragEventArgs e) =>
        e.AcceptedOperation = ReceiverOf(sender) is not null && e.DataView.Contains(StandardDataFormats.StorageItems) ? DataPackageOperation.Copy : DataPackageOperation.None;

    private async void OnDrop(object sender, DragEventArgs e)
    {
        if (ReceiverOf(sender) is not { } peer || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var items = await e.DataView.GetStorageItemsAsync();
        await Model.SendFilesAsync(items.Select(i => i.Path).ToList(), peer);
    }

    private void OnCodes(object sender, RoutedEventArgs e)
    {
        // The row is still missing while the list creates its controls.
        if (sender is ToggleSwitch { Tag: PeerRow row } toggle) _ = Model.Devices.AllowCodesAsync(row, toggle.IsOn);
    }

    private void OnOpenBluetooth(object sender, RoutedEventArgs e) => _ = Launcher.LaunchUriAsync(new Uri("ms-settings:bluetooth"));

    private void OnDeviceSettings(object sender, RoutedEventArgs e)
    {
        var row = RowOf<KnownRow>(sender);
        row.IsOpen = !row.IsOpen;
    }

    private void OnRuleChanged(object sender, SelectionChangedEventArgs e)
    {
        // The row is still missing while the list creates its controls.
        if (sender is ComboBox { SelectedIndex: >= 0, Tag: KnownRow row } box) _ = Model.Known.SetRuleAsync(row, (DeviceRule)box.SelectedIndex);
    }

    private void OnSaveTag(object sender, RoutedEventArgs e) => _ = Model.Known.SaveTagAsync(RowOf<KnownRow>(sender));

    private void OnTagKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter) _ = Model.Known.SaveTagAsync(RowOf<KnownRow>(sender));
    }

    private void OnChooseTag(object sender, RoutedEventArgs e)
    {
        var row = RowOf<KnownRow>(sender);
        var menu = new MenuFlyout();
        foreach (var tag in Model.Known.Tags) menu.Items.Add(Look.Item(tag, () => Choose(tag)));
        if (row.HasTag)
        {
            menu.Items.Add(new MenuFlyoutSeparator());
            menu.Items.Add(Look.Item("No tag", () => Choose("")));
        }
        menu.ShowAt((FrameworkElement)sender);

        void Choose(string tag)
        {
            row.TagInput = tag;
            _ = Model.Known.SaveTagAsync(row);
        }
    }

    private async void OnForget(object sender, RoutedEventArgs e)
    {
        var row = RowOf<KnownRow>(sender);
        if (await Look.ConfirmAsync(this, $"Delete {row.Name}?", "It can then send to this PC only with a new one-time code.", "Delete")) await Model.Known.ForgetAsync(row);
    }
}
