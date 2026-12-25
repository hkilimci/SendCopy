using SendCopy.Presentation;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.UI.WindowsAndMessaging;

namespace SendCopy.Platform;

/// Small questions and requests to the desktop.
public static class Desktop
{
    public static (int X, int Y) Cursor => PInvoke.GetCursorPos(out var point) ? (point.X, point.Y) : default;

    /// Pixels for each layout unit on the screen of this window.
    public static double ScaleOf(nint window) => PInvoke.GetDpiForWindow((HWND)window) / 96.0;

    /// Brings a window to the front. Windows allows it only right after the user used this app or its shortcut.
    public static void Activate(nint window) => PInvoke.SetForegroundWindow((HWND)window);

    /// For problems before the app has a window.
    public static void ShowError(string text) => PInvoke.MessageBox(default, text, "SendCopy", MESSAGEBOX_STYLE.MB_ICONERROR);
}
