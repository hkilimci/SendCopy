using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using SendCopy.Domain;
using SendCopy.Platform;
using SendCopy.Presentation;

namespace SendCopy.App;

/// The quick paste panel. It opens over the app that the user works in, and pastes into it.
public sealed partial class PanelWindow : Window
{
    private const int ListWidth = 410, PreviewWidth = 520, FullHeight = 600, CompactHeight = 440;
    /// A click on the tray icon first closes the panel, because the panel is no longer active.
    private static readonly TimeSpan ClickPause = TimeSpan.FromMilliseconds(300);

    private ActiveApp? _target;
    private DateTime _closed;
    private bool _isActive;

    public PanelWindow()
    {
        InitializeComponent();
        Pane.List = Model.Panel;
        Pane.Chosen += entry => _ = PasteAsync(entry);
        Pane.CanPaste = () => _target is not null;
        Pane.PasteRequested += (entry, plain) => _ = PasteAsync(entry, plain);
        var presenter = OverlappedPresenter.Create();
        (presenter.IsAlwaysOnTop, presenter.IsResizable, presenter.IsMaximizable, presenter.IsMinimizable) = (true, false, false, false);
        presenter.SetBorderAndTitleBar(true, false);
        AppWindow.SetPresenter(presenter);
        AppWindow.IsShownInSwitchers = false;
        Activated += (_, e) =>
        {
            _isActive = e.WindowActivationState != WindowActivationState.Deactivated;
            if (!_isActive) Dismiss();
        };
    }

    public AppModel Model => App.Model;
    public bool IsOpen => AppWindow.IsVisible;

    private nint Handle => WinRT.Interop.WindowNative.GetWindowHandle(this);

    /// Opened with the shortcut: in the middle of the screen with the mouse.
    public void Toggle(ActiveApp? target)
    {
        if (IsOpen) Dismiss();
        else Open(target, Model.Settings.CompactPanel, Desktop.Cursor, atCursor: false);
    }

    /// Opened with the tray icon. It always shows all functions.
    public void Toggle(int x, int y, ActiveApp? target)
    {
        if (IsOpen) Dismiss();
        else if (DateTime.UtcNow - _closed > ClickPause) Open(target, false, (x, y), atCursor: true);
    }

    private void Open(ActiveApp? target, bool compact, (int X, int Y) point, bool atCursor)
    {
        _target = target;
        var full = compact ? Visibility.Collapsed : Visibility.Visible;
        (Top.Visibility, Incoming.Visibility, Actions.Visibility, Bottom.Visibility, Preview.Visibility) = (full, full, full, full, Visibility.Collapsed);
        PasteButton.Content = target is null ? "Copy" : "Paste";
        Model.Panel.Reset();

        var area = DisplayArea.GetFromPoint(new(point.X, point.Y), DisplayAreaFallback.Nearest).WorkArea;
        // The size in pixels is known only on the right screen.
        AppWindow.Move(new(area.X, area.Y));
        var (width, height) = (WidthFor(ListWidth), Math.Min((int)((compact ? CompactHeight : FullHeight) * Desktop.ScaleOf(Handle)), area.Height));
        var (left, top) = atCursor ? (point.X - width / 2, point.Y - height) : (area.X + (area.Width - width) / 2, area.Y + (area.Height - height) / 2);
        AppWindow.MoveAndResize(new(Math.Clamp(left, area.X, area.X + area.Width - width), Math.Clamp(top, area.Y, area.Y + area.Height - height), width, height));
        AppWindow.Show();
        Activate();
        Desktop.Activate(Handle);
        Pane.Focus();
    }

    /// `first` can activate another window. Otherwise the user returns to the app from before. Windows itself would often choose
    /// the main window of SendCopy. A user who has gone to another window already stays there.
    private void Dismiss(Action? first = null)
    {
        if (!IsOpen) return;
        _closed = DateTime.UtcNow;
        if (first is not null) first();
        else if (_isActive) _target?.Activate();
        AppWindow.Hide();
    }

    private async Task PasteAsync(ClipEntry entry, bool plain = false)
    {
        if (await Model.CopyToPasteAsync(entry, plain) is not { } isReady) return;
        Task<bool>? pasting = null;
        // The other app gets the focus while SendCopy may still give it away.
        Dismiss(() => pasting = _target?.PasteAsync(isReady));
        if (pasting is not null && !await pasting) Model.Activity.Note(isReady() ? "Copied. Press Ctrl+V to paste." : "Something else came to the clipboard. Choose the item again.");
    }

    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        if (PanelKey.From((int)e.Key, Keyboard.Modifiers) is not { } key) return;
        // Enter presses the button that has the focus.
        if (key.Action == PanelAction.Paste && FocusManager.GetFocusedElement(Root.XamlRoot) is ButtonBase) return;
        // Delete belongs to the search field while there is text behind the cursor.
        if (key.Action == PanelAction.Delete && FocusManager.GetFocusedElement(Root.XamlRoot) is TextBox box
            && (box.SelectionLength > 0 || box.SelectionStart < box.Text.Length)) return;
        e.Handled = true;
        var selected = Model.Panel.Selected?.Entry;
        switch (key.Action)
        {
            case PanelAction.Up: Model.Panel.Move(-1); break;
            case PanelAction.Down: Model.Panel.Move(1); break;
            case PanelAction.Paste when selected is not null: _ = PasteAsync(selected); break;
            case PanelAction.PastePlain when selected is not null: _ = PasteAsync(selected, plain: true); break;
            case PanelAction.Copy when selected is not null: _ = CopyAsync(selected); break;
            // A key that stays down must not empty the history.
            case PanelAction.Delete when selected is not null && !e.KeyStatus.WasKeyDown: Model.Delete(selected); break;
            case PanelAction.PasteSlot when Model.Panel.AtSlot(key.Slot) is { } entry: _ = PasteAsync(entry); break;
            case PanelAction.Preview: ShowPreview(Preview.Visibility == Visibility.Collapsed); break;
            case PanelAction.Close:
                if (Preview.Visibility == Visibility.Visible) ShowPreview(false);
                else if (Model.Panel.Search.Length > 0) Model.Panel.Search = "";
                else Dismiss();
                break;
        }
    }

    private async Task CopyAsync(ClipEntry entry)
    {
        if (await Model.CopyAsync(entry)) Dismiss();
    }

    /// The width of the window in pixels. Its frame, mostly invisible, is not a part of the content.
    private int WidthFor(int content) => (int)Math.Ceiling(content * Desktop.ScaleOf(Handle)) + AppWindow.Size.Width - AppWindow.ClientSize.Width;

    /// Makes the panel wider to the right, or moves it left when the screen ends.
    private void ShowPreview(bool on)
    {
        Preview.Visibility = on ? Visibility.Visible : Visibility.Collapsed;
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
        var width = Math.Min(WidthFor(ListWidth + (on ? PreviewWidth : 0)), area.Width);
        var left = Math.Clamp(AppWindow.Position.X, area.X, area.X + area.Width - width);
        AppWindow.MoveAndResize(new(left, AppWindow.Position.Y, width, AppWindow.Size.Height));
    }

    private void OnPause(object sender, RoutedEventArgs e) => Model.TogglePause();
    private void OnOpenMain(object sender, RoutedEventArgs e) => App.ShowMain();
    private void OnOpenSettings(object sender, RoutedEventArgs e) => App.ShowMain(Section.Settings);

    private void OnPaste(object sender, RoutedEventArgs e)
    {
        if (Model.Panel.Selected is { } row) _ = PasteAsync(row.Entry);
    }

    private void OnSendMenu(object? sender, object e)
    {
        if (Model.Panel.Selected is { } row) Look.FillSendMenu(((MenuFlyout)sender!).Items, row.Entry);
    }
}
