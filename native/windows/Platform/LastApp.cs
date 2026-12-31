using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.UI.Accessibility;

namespace SendCopy.Platform;

/// Remembers the window that the user worked in, because a click on the tray icon makes the taskbar active.
/// Create it on the UI thread.
public sealed class LastApp : IDisposable
{
    /// The taskbar, and the small windows with its hidden icons.
    private static readonly string[] Taskbar = ["Shell_TrayWnd", "Shell_SecondaryTrayWnd", "NotifyIconOverflowWindow", "TopLevelWindowForOverflowXamlIsland"];

    /// Windows keeps only a pointer to it, so this field must hold it.
    private readonly WINEVENTPROC _changed;
    private readonly SafeHandle _hook;
    private HWND _window;

    /// The quick paste panel is never the app that the user came from.
    public nint Panel { get; set; }

    public LastApp()
    {
        Remember(PInvoke.GetForegroundWindow());
        // Windows calls this from the message loop of the UI thread.
        _changed = (_, _, window, _, _, _, _) => Remember(window);
        _hook = PInvoke.SetWinEventHook(PInvoke.EVENT_SYSTEM_FOREGROUND, PInvoke.EVENT_SYSTEM_FOREGROUND, null, _changed, 0, 0, PInvoke.WINEVENT_OUTOFCONTEXT);
    }

    /// Null when the window was closed, or when it was one of SendCopy.
    public ActiveApp? Current => ActiveApp.From(_window);

    public void Dispose() => _hook.Dispose();

    internal static bool IsTaskbar(string windowClass) => Taskbar.Contains(windowClass);

    private void Remember(HWND window)
    {
        if (!window.IsNull && (nint)window != Panel && !IsTaskbar(ClassOf(window))) _window = window;
    }

    private static unsafe string ClassOf(HWND window)
    {
        var name = stackalloc char[256];
        return new(name, 0, PInvoke.GetClassName(window, name, 256));
    }
}
