using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using SendCopy.Platform;
using SendCopy.Presentation;
using Windows.System;

namespace SendCopy.App.Views;

public sealed partial class SettingsView : UserControl
{
    public SettingsView()
    {
        InitializeComponent();
        // Set before the handlers can see a difference to the model.
        CompactSwitch.IsOn = Model.Settings.CompactPanel;
        ShareSwitch.IsOn = Model.SharesCopies;
        CopySwitch.IsOn = Model.CopiesReceived;
        AppearanceBox.SelectedIndex = (int)Model.Settings.Appearance;
        RelayBox.SelectedIndex = Model.Devices.UsesOwnRelay ? 1 : 0;
        NameBox.PlaceholderText = Environment.MachineName;
        KeepBox.ItemsSource = AppModel.KeepChoices.Select(Texts.KeepDays).ToList();
        KeepBox.SelectedIndex = AppModel.KeepChoices.ToList().IndexOf(Model.KeepDays);
        // The entry in Windows always starts the app with its usual data folder.
        StartSwitch.IsEnabled = Program.UsesDefaultData;
        Loaded += async (_, _) =>
        {
            // The user can add the language meanwhile.
            TurkishHint.Visibility = PictureReader.IsTurkishMissing ? Visibility.Visible : Visibility.Collapsed;
            if (Model.Devices.IsOnline) Model.RefreshTraffic();
            // Task Manager can change this too.
            StartSwitch.IsOn = await App.SignInStart.IsOnAsync();
        };
    }

    public AppModel Model => App.Model;
    public ShortcutModel Shortcut => App.Shortcut;

    private void OnConnect(object sender, RoutedEventArgs e) => _ = Model.Devices.ToggleConnectionAsync();
    private void OnRelayChanged(object sender, SelectionChangedEventArgs e) => Model.Devices.UsesOwnRelay = RelayBox.SelectedIndex == 1;
    private void OnRename(object sender, RoutedEventArgs e) => _ = Model.Devices.RenameAsync();

    private void OnNameKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter) _ = Model.Devices.RenameAsync();
    }

    private void OnAppearanceChanged(object sender, SelectionChangedEventArgs e)
    {
        var appearance = (Appearance)AppearanceBox.SelectedIndex;
        if (appearance != Model.Settings.Appearance) Model.ChangeSettings(s => s with { Appearance = appearance });
    }

    private async void OnStartAtSignIn(object sender, RoutedEventArgs e)
    {
        var on = StartSwitch.IsOn;
        if (on == await App.SignInStart.IsOnAsync()) return;
        try { await App.SignInStart.SetAsync(on); }
        catch (Exception error) when (error is UnauthorizedAccessException or System.Security.SecurityException or IOException or InvalidOperationException)
        {
            Model.Activity.Note($"Could not change the start at sign-in: {error.Message}");
        }
        StartSwitch.IsOn = await App.SignInStart.IsOnAsync();
    }

    private void OnShareCopies(object sender, RoutedEventArgs e)
    {
        Model.SharesCopies = ShareSwitch.IsOn;
        // The choice may not have been saved. The switch must never say that nothing is sent when that is wrong.
        ShareSwitch.IsOn = Model.SharesCopies;
    }

    private void OnCopyReceived(object sender, RoutedEventArgs e)
    {
        Model.CopiesReceived = CopySwitch.IsOn;
        CopySwitch.IsOn = Model.CopiesReceived;
    }

    private void OnOpenLanguages(object sender, RoutedEventArgs e) => _ = Launcher.LaunchUriAsync(new Uri("ms-settings:regionlanguage"));

    private void OnRecord(object sender, RoutedEventArgs e) => Shortcut.Record(!Shortcut.IsRecording);
    private void OnRecordLostFocus(object sender, RoutedEventArgs e) => Shortcut.Record(false);
    private void OnReset(object sender, RoutedEventArgs e) => Shortcut.Reset();

    /// While the button waits for new keys, no other control gets them.
    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        if (!Shortcut.IsRecording) return;
        e.Handled = true;
        if (!e.KeyStatus.WasKeyDown) Shortcut.Press((int)e.Key, Keyboard.Modifiers);
    }

    private void OnCompact(object sender, RoutedEventArgs e)
    {
        if (CompactSwitch.IsOn != Model.Settings.CompactPanel) Model.ChangeSettings(s => s with { CompactPanel = CompactSwitch.IsOn });
    }

    private void OnKeepChanged(object sender, SelectionChangedEventArgs e)
    {
        if (KeepBox.SelectedIndex < 0) return;
        Model.KeepDays = AppModel.KeepChoices[KeepBox.SelectedIndex];
        KeepBox.SelectedIndex = AppModel.KeepChoices.ToList().IndexOf(Model.KeepDays);
    }
}
