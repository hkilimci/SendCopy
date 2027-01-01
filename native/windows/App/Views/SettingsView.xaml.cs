using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.Windows.Storage.Pickers;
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
            RefreshAgents();
            if (App.Agents is { } agents) agents.Stopped += OnAgentsStopped;
            // The user can add the language meanwhile.
            TurkishHint.Visibility = PictureReader.IsTurkishMissing ? Visibility.Visible : Visibility.Collapsed;
            if (Model.Devices.IsOnline) Model.RefreshTraffic();
            // Task Manager can change this too.
            StartSwitch.IsOn = await App.SignInStart.IsOnAsync();
        };
        Unloaded += (_, _) => { if (App.Agents is { } agents) agents.Stopped -= OnAgentsStopped; };
    }

    public AppModel Model => App.Model;
    public ShortcutModel Shortcut => App.Shortcut;

    private readonly ClaudeDesktop _claude = new(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
        "Claude", "claude_desktop_config.json"), App.AgentPath);

    private void OnAgentsStopped(string message) => RefreshAgents();

    private void RefreshAgents()
    {
        if (App.Agents is not { } agents) return;
        AgentSection.Visibility = Visibility.Visible;
        AgentsSwitch.IsOn = agents.IsAllowed;
        AgentsStoppedHint.Visibility = agents.IsAllowed && !agents.IsEnabled ? Visibility.Visible : Visibility.Collapsed;
        AgentOptions.Visibility = agents.IsEnabled ? Visibility.Visible : Visibility.Collapsed;
        AgentFolders.Children.Clear();
        if (!agents.IsEnabled) return;
        foreach (var path in agents.Folders)
        {
            var row = new Grid { ColumnSpacing = 8 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.Children.Add(new TextBlock { Text = path, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center });
            var remove = new Button { Content = "Remove" };
            remove.Click += (_, _) =>
            {
                Model.Activity.Try(() => agents.RemoveFolder(path));
                RefreshAgents();
            };
            Grid.SetColumn(remove, 1);
            row.Children.Add(remove);
            AgentFolders.Children.Add(row);
        }
        ClaudeButton.Content = StorePackage.IsCurrent ? "Copy Claude Desktop config"
            : _claude.IsConnected ? "Disconnect Claude Desktop" : "Connect Claude Desktop";
    }

    private void OnAgents(object sender, RoutedEventArgs e)
    {
        if (App.Agents is not { } agents || agents.IsAllowed == AgentsSwitch.IsOn) return;
        Model.Activity.Try(() => agents.SetEnabled(AgentsSwitch.IsOn));
        RefreshAgents();
    }

    private async void OnAddAgentFolder(object sender, RoutedEventArgs e)
    {
        if (await new FolderPicker(XamlRoot.ContentIslandEnvironment.AppWindowId).PickSingleFolderAsync() is { } folder &&
            App.Agents is { IsEnabled: true } agents)
        {
            Model.Activity.Try(() => agents.AddFolder(folder.Path));
            RefreshAgents();
        }
    }

    private void OnCopyCodex(object sender, RoutedEventArgs e) => CopyCommand("codex mcp add");
    private void OnCopyClaude(object sender, RoutedEventArgs e) => CopyCommand("claude mcp add --scope user");

    private async void CopyCommand(string prefix)
    {
        var command = $"{prefix} sendcopy -- '{App.AgentPath.Replace("'", "''")}'";
        if (await Model.CopyAgentCommandAsync(command)) Model.Activity.Note("Command copied. Paste it in PowerShell.");
    }

    private async void OnClaudeDesktop(object sender, RoutedEventArgs e)
    {
        // MSIX can redirect AppData writes into the package's private storage.
        if (StorePackage.IsCurrent)
        {
            var config = JsonSerializer.Serialize(new { mcpServers = new { sendcopy = new { command = App.AgentPath } } });
            if (await Model.CopyAgentCommandAsync(config))
                Model.Activity.Note("Config copied. Merge the sendcopy entry into mcpServers in Claude Desktop's config, then restart Claude Desktop.", stays: true);
            return;
        }
        if (Model.Activity.Try(() => _claude.SetConnected(!_claude.IsConnected)))
            Model.Activity.Note("Quit Claude Desktop and reopen it to apply the change.");
        RefreshAgents();
    }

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
