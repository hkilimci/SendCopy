using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendCopy.App.Views;
using SendCopy.Platform;

namespace SendCopy.App;

/// The window with all functions. Closing only hides it, because SendCopy continues in the taskbar.
public sealed partial class MainWindow : Window
{
    private readonly UserControl?[] _pages = new UserControl?[Enum.GetValues<Section>().Length];

    public MainWindow()
    {
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(Header);
        AppWindow.SetIcon(App.Asset("SendCopy.ico"));
        var scale = Desktop.ScaleOf(Handle);
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
        // Wide enough for the names of the pages. Windows itself may place a new window partly outside the screen.
        var (width, height) = (Math.Min((int)(1060 * scale), area.Width), Math.Min((int)(680 * scale), area.Height));
        AppWindow.MoveAndResize(new(area.X + (area.Width - width) / 2, area.Y + (area.Height - height) / 2, width, height));
        if (AppWindow.Presenter is OverlappedPresenter presenter) (presenter.PreferredMinimumWidth, presenter.PreferredMinimumHeight) = ((int)(760 * scale), (int)(480 * scale));
        AppWindow.Closing += (_, e) =>
        {
            e.Cancel = true;
            App.Shortcut.Record(false);
            App.Model.HideCodes();
            AppWindow.Hide();
        };
        Activated += (_, e) =>
        {
            IsActive = e.WindowActivationState != WindowActivationState.Deactivated;
            if (!IsActive) App.Shortcut.Record(false);
        };
        App.Model.Transfers.PropertyChanged += (_, _) => ShowBadges();
        App.Model.Devices.PropertyChanged += (_, _) => ShowBadges();
        ShowBadges();
    }

    public bool IsActive { get; private set; }

    private nint Handle => WinRT.Interop.WindowNative.GetWindowHandle(this);

    public void Open(Section? section)
    {
        if (section is null && Navigation.SelectedItem is null) section = Section.History;
        if (section is { } next) Navigation.SelectedItem = next == Section.Settings ? Navigation.SettingsItem : Navigation.MenuItems[(int)next];
        AppWindow.Show();
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } presenter) presenter.Restore();
        Activate();
        Desktop.Activate(Handle);
    }

    private void OnSelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        App.Shortcut.Record(false);
        var section = args.IsSettingsSelected ? Section.Settings : (Section)Navigation.MenuItems.IndexOf(args.SelectedItem);
        Page.Content = _pages[(int)section] ??= section switch
        {
            Section.History => new HistoryView(),
            Section.Devices => new DevicesView(),
            Section.Transfers => new TransfersView(),
            _ => new SettingsView(),
        };
    }

    /// What waits for an answer of the user.
    private void ShowBadges()
    {
        foreach (var (badge, count) in new[] { (IncomingBadge, App.Model.Transfers.WaitingCount), (WaitingBadge, App.Model.Devices.WaitingCount) })
            (badge.Value, badge.Visibility) = (count, count > 0 ? Visibility.Visible : Visibility.Collapsed);
    }
}
