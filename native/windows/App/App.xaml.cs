using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.Win32;
using SendCopy.Platform;
using SendCopy.Presentation;
using SendCopy.Session;

namespace SendCopy.App;

public enum Section { History, Devices, Transfers, Settings }

/// Creates the parts of the app, connects them, and owns the windows.
public partial class App : Application
{
    private static readonly TimeSpan TickPause = TimeSpan.FromMilliseconds(500);
    private static App _app = null!;

    private MessageWindow _messages = null!;
    private SystemClipboard _clipboard = null!;
    private Hotkey _hotkey = null!;
    private TrayIcon _tray = null!;
    private MainWindow? _main;
    private LastApp _lastApp = null!;
    private PanelWindow? _panel;
    private DispatcherQueueTimer? _timer;
    private bool _isQuitting;
    /// The page that the last notification is about.
    private Section _noticeSection;
    private readonly string? _initialFile;
    private readonly bool _isAtSignIn;

    public App() : this(null, false) { }

    internal App(string? initialFile, bool isAtSignIn)
    {
        _initialFile = initialFile;
        _isAtSignIn = isAtSignIn;
        InitializeComponent();
        _app = this;
        DispatcherShutdownMode = DispatcherShutdownMode.OnExplicitShutdown;
        UnhandledException += (_, e) => LogCrash(e.Exception);
    }

    /// The state that all windows show.
    public static AppModel Model { get; private set; } = null!;
    public static ShortcutModel Shortcut { get; private set; } = null!;
    internal static AgentServer? Agents { get; private set; }
    private const string AgentExecutable = "sendcopy-mcp.exe";
    internal static string AgentPath => StorePackage.IsCurrent
        ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Microsoft", "WindowsApps", AgentExecutable)
        : Path.Combine(AppContext.BaseDirectory, AgentExecutable);
    internal static PictureReader Pictures { get; } = new();
    internal static ISignInStart SignInStart { get; } = StorePackage.IsCurrent
        ? new StoreSignInStart()
        : new SignInStart(Registry.CurrentUser, Environment.ProcessPath ?? throw new InvalidOperationException("SendCopy executable path is unavailable."));

    /// Shows the main window. Without a section it stays on the current one.
    public static void ShowMain(Section? section = null)
    {
        if (_app._main is null) ApplyAppearance(_app._main = new());
        _app._main.Open(section);
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        try { Start(); }
        catch (Exception error)
        {
            // For example a damaged key. A new one would make the saved data unreadable for good.
            LogCrash(error);
            Desktop.ShowError($"SendCopy cannot start: {error.Message}\n\nThe saved data was not changed.");
            Exit();
        }
    }

    private void Start()
    {
        Directory.CreateDirectory(Program.DataFolder);
        _messages = new(MessageWindow.NameFor(Program.DataFolder));
        _clipboard = new(_messages, () => !Model.IsPaused);
        var options = new SessionOptions(Path.Combine(Program.DataFolder, "data"), Downloads(), Environment.MachineName);
        var session = new RelaySession(options, new DpapiSecrets(Path.Combine(Program.DataFolder, "secrets")), new CoreClient(), pictures: Pictures);
        Model = new(session, _clipboard, new(Path.Combine(Program.DataFolder, "app.json")));
        if (File.Exists(Path.Combine(AppContext.BaseDirectory, AgentExecutable)))
        {
            Agents = new(session, Program.DataFolder);
            Agents.Stopped += message => Model.Activity.Note(message);
            if (session.Settings.AgentsAllowed) Model.Activity.Try(() => Agents.SetEnabled(true));
        }
        _clipboard.Copied += Model.Record;
        _clipboard.Skipped += message => Model.Activity.Note(message);

        _hotkey = new(_messages);
        Shortcut = new(_hotkey, Model);
        _panel = new();
        ApplyAppearance(_panel);
        Model.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName != nameof(AppModel.Settings)) return;
            ApplyAppearance(_panel);
            if (_main is not null) ApplyAppearance(_main);
        };
        _lastApp = new() { Panel = _panel.Handle };
        _hotkey.Pressed += () => _panel.Toggle(ActiveApp.Current());

        _tray = new(_messages, Asset("SendCopy.ico"), Asset("SendCopyAttention.ico"), () => new MenuItem[]
        {
            new("Open SendCopy", () => ShowMain()),
            new(Model.PauseLabel, Model.TogglePause),
            new("Quit SendCopy", Quit),
        });
        _tray.Selected += (x, y) => _panel.Toggle(x, y, _lastApp.Current);
        _tray.NotificationSelected += () => ShowMain(_noticeSection);
        _messages.ShowRequested += () => ShowMain();
        _messages.FileRequested += ShowSelectedFile;
        Model.Transfers.Attention += (title, text) => Notify(Section.Transfers, title, text);
        Model.Devices.Attention += (title, text) => Notify(Section.Devices, title, text);
        Model.CodeArrived += (title, text) => Notify(Section.Devices, title, text);
        Model.Transfers.PropertyChanged += (_, _) => UpdateTray();
        Model.Devices.PropertyChanged += (_, _) => UpdateTray();
        Shortcut.PropertyChanged += (_, _) => UpdateTray();
        UpdateTray();

        _timer = DispatcherQueue.GetForCurrentThread().CreateTimer();
        _timer.Interval = TickPause;
        _timer.Tick += (_, _) => Model.Tick();
        _timer.Start();

        // Windows would not see what the package from the Store writes to the registry.
        if (Program.UsesDefaultData && !StorePackage.IsCurrent)
        {
            try { ExplorerMenu.Register(); }
            catch (Exception error) when (error is UnauthorizedAccessException or System.Security.SecurityException or IOException)
            {
                Model.Activity.Note($"Could not add SendCopy to File Explorer: {error.Message}");
            }
            try { (SignInStart as SignInStart)?.Refresh(); }
            catch (Exception error) when (error is UnauthorizedAccessException or System.Security.SecurityException or IOException)
            {
                Model.Activity.Note($"Could not update the start at sign-in: {error.Message}");
            }
        }
        // Otherwise the first start shows only a small icon, and Windows may even hide that.
        var firstStart = !Model.Settings.WasStarted;
        if (firstStart) Model.ChangeSettings(s => s with { WasStarted = true });
        if (_initialFile is not null) ShowSelectedFile(_initialFile);
        else if (firstStart && !_isAtSignIn) ShowMain(Section.History);
    }

    private static void ShowSelectedFile(string file)
    {
        Model.SelectFile(file);
        ShowMain(Section.Devices);
    }

    /// Something waits for the user's answer. An open window shows it already.
    private void Notify(Section section, string title, string text)
    {
        if (_main is { IsActive: true } || _panel is { IsOpen: true }) return;
        _noticeSection = section;
        _tray.Notify(title, text);
    }

    private void UpdateTray() => _tray.Show(
        $"SendCopy — {(Shortcut.IsActive ? Shortcut.Text : "shortcut unavailable")}", Model.Transfers.WaitingCount + Model.Devices.WaitingCount > 0);

    /// A window itself has no theme, so its content and its title buttons get the choice of the user.
    private static void ApplyAppearance(Window window)
    {
        var (theme, buttons) = Model.Settings.Appearance switch
        {
            Appearance.Light => (ElementTheme.Light, TitleBarTheme.Light),
            Appearance.Dark => (ElementTheme.Dark, TitleBarTheme.Dark),
            _ => (ElementTheme.Default, TitleBarTheme.UseDefaultAppMode),
        };
        ((FrameworkElement)window.Content).RequestedTheme = theme;
        if (window is MainWindow && AppWindowTitleBar.IsCustomizationSupported()) window.AppWindow.TitleBar.PreferredTheme = buttons;
    }

    /// Transfers continue after the next start.
    private async void Quit()
    {
        if (_isQuitting) return;
        _isQuitting = true;
        _timer?.Stop();
        Agents?.Dispose();
        _hotkey.Dispose();
        _tray.Dispose();
        _lastApp.Dispose();
        _clipboard.Dispose();
        await Model.DisposeAsync();
        _messages.Dispose();
        Exit();
    }

    public static string Asset(string name) => Path.Combine(AppContext.BaseDirectory, "Assets", name);

    private static string Downloads()
    {
        // The user can move this folder.
        try { return Windows.Storage.UserDataPaths.GetDefault().Downloads; }
        catch (Exception) { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads"); }
    }

    private static void LogCrash(Exception error)
    {
        try { File.WriteAllText(Path.Combine(Program.DataFolder, "crash.log"), $"{DateTimeOffset.Now:u}\n{error}\n"); }
        catch (Exception) { /* The crash itself matters more. */ }
    }
}
