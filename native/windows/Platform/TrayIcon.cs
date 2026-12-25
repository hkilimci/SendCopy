using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.UI.Shell;
using Windows.Win32.UI.WindowsAndMessaging;

namespace SendCopy.Platform;

public sealed record MenuItem(string Text, Action Run);

/// The icon in the notification area of the taskbar.
public sealed class TrayIcon : IDisposable
{
    private const uint Callback = PInvoke.WM_APP + 1;
    private static readonly uint TaskbarCreated = PInvoke.RegisterWindowMessage("TaskbarCreated");

    private readonly MessageWindow _window;
    private readonly Func<IReadOnlyList<MenuItem>> _menu;
    private readonly HICON _icon, _attentionIcon;
    private string _tip = "SendCopy";
    private bool _needsAttention;

    /// `menu` is read each time the user opens it.
    public TrayIcon(MessageWindow window, string iconFile, string attentionIconFile, Func<IReadOnlyList<MenuItem>> menu)
    {
        (_window, _menu, _icon, _attentionIcon) = (window, menu, Load(iconFile), Load(attentionIconFile));
        window.Received += OnMessage;
        Add();
    }

    /// The user clicked the icon, at this point of the screen.
    public event Action<int, int>? Selected;
    /// The user clicked a notification.
    public event Action? NotificationSelected;

    public void Show(string tip, bool needsAttention)
    {
        if ((tip, needsAttention) == (_tip, _needsAttention)) return;
        (_tip, _needsAttention) = (tip, needsAttention);
        Send(NOTIFY_ICON_MESSAGE.NIM_MODIFY, Data());
    }

    public void Notify(string title, string text)
    {
        var data = Data();
        data.uFlags |= NOTIFY_ICON_DATA_FLAGS.NIF_INFO;
        data.szInfoTitle = Shorten(title, 63);
        data.szInfo = Shorten(text, 255);
        data.dwInfoFlags = NOTIFY_ICON_INFOTIP_FLAGS.NIIF_RESPECT_QUIET_TIME;
        Send(NOTIFY_ICON_MESSAGE.NIM_MODIFY, data);
    }

    public void Dispose()
    {
        _window.Received -= OnMessage;
        Send(NOTIFY_ICON_MESSAGE.NIM_DELETE, Data());
        PInvoke.DestroyIcon(_icon);
        PInvoke.DestroyIcon(_attentionIcon);
    }

    private void Add()
    {
        var data = Data();
        Send(NOTIFY_ICON_MESSAGE.NIM_ADD, data);
        data.Anonymous.uVersion = PInvoke.NOTIFYICON_VERSION_4;
        Send(NOTIFY_ICON_MESSAGE.NIM_SETVERSION, data);
    }

    private NOTIFYICONDATAW Data() => new()
    {
        cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(), hWnd = _window.Handle, uID = 1, uCallbackMessage = Callback,
        uFlags = NOTIFY_ICON_DATA_FLAGS.NIF_MESSAGE | NOTIFY_ICON_DATA_FLAGS.NIF_ICON | NOTIFY_ICON_DATA_FLAGS.NIF_TIP | NOTIFY_ICON_DATA_FLAGS.NIF_SHOWTIP,
        hIcon = _needsAttention ? _attentionIcon : _icon, szTip = Shorten(_tip, 127),
    };

    private void OnMessage(uint message, nuint wParam, nint lParam)
    {
        // Explorer started again, and all icons are gone.
        if (message == TaskbarCreated) Add();
        if (message != Callback) return;
        var (x, y) = ((int)(short)(wParam & 0xFFFF), (int)(short)((wParam >> 16) & 0xFFFF));
        switch ((uint)(lParam & 0xFFFF))
        {
            case PInvoke.NIN_SELECT or (PInvoke.NIN_SELECT | PInvoke.NINF_KEY): Selected?.Invoke(x, y); break;
            case PInvoke.NIN_BALLOONUSERCLICK: NotificationSelected?.Invoke(); break;
            case PInvoke.WM_CONTEXTMENU: OpenMenu(x, y); break;
        }
    }

    private unsafe void OpenMenu(int x, int y)
    {
        var items = _menu();
        var menu = PInvoke.CreatePopupMenu();
        try
        {
            for (var i = 0; i < items.Count; i++) fixed (char* text = items[i].Text) PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_STRING, (nuint)(i + 1), text);
            // Without this the menu stays open when the user clicks elsewhere.
            PInvoke.SetForegroundWindow(_window.Handle);
            var chosen = PInvoke.TrackPopupMenuEx(menu, (uint)(TRACK_POPUP_MENU_FLAGS.TPM_RETURNCMD | TRACK_POPUP_MENU_FLAGS.TPM_NONOTIFY | TRACK_POPUP_MENU_FLAGS.TPM_BOTTOMALIGN), x, y, _window.Handle, null);
            PInvoke.PostMessage(_window.Handle, PInvoke.WM_NULL, default, default);
            if (chosen.Value > 0) items[chosen.Value - 1].Run();
        }
        finally { PInvoke.DestroyMenu(menu); }
    }

    /// The taskbar can be missing for a moment. `TaskbarCreated` then adds the icon.
    private static void Send(NOTIFY_ICON_MESSAGE message, in NOTIFYICONDATAW data) => PInvoke.Shell_NotifyIcon(message, data);

    private static unsafe HICON Load(string file)
    {
        fixed (char* path = file)
        {
            var (width, height) = (PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CXSMICON), PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CYSMICON));
            var icon = PInvoke.LoadImage(default, path, GDI_IMAGE_TYPE.IMAGE_ICON, width, height, IMAGE_FLAGS.LR_LOADFROMFILE);
            return icon.IsNull ? throw new System.ComponentModel.Win32Exception() : (HICON)icon.Value;
        }
    }

    private static string Shorten(string text, int length) => text.Length <= length ? text : text[..(length - 1)] + "…";
}
