using System.Diagnostics;
using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Security;
using Windows.Win32.System.Threading;
using Windows.Win32.UI.Input.KeyboardAndMouse;

namespace SendCopy.Platform;

/// The window that the user worked in when the panel opened.
public sealed class ActiveApp
{
    private static readonly VIRTUAL_KEY[] OtherModifiers =
        [VIRTUAL_KEY.VK_LSHIFT, VIRTUAL_KEY.VK_RSHIFT, VIRTUAL_KEY.VK_LMENU, VIRTUAL_KEY.VK_RMENU, VIRTUAL_KEY.VK_LWIN, VIRTUAL_KEY.VK_RWIN];

    private readonly HWND _window;
    private readonly uint _process;

    private ActiveApp(HWND window, uint process, string name) => (_window, _process, Name) = (window, process, name);

    public string Name { get; }

    /// Null when SendCopy itself is active, because there is nothing to paste into.
    public static ActiveApp? Current() => From(PInvoke.GetForegroundWindow());

    internal static unsafe ActiveApp? From(HWND window)
    {
        uint process;
        if (window.IsNull || PInvoke.GetWindowThreadProcessId(window, &process) == 0 || process == Environment.ProcessId) return null;
        try
        {
            using var app = Process.GetProcessById((int)process);
            return new(window, process, app.ProcessName);
        }
        // It ended just now.
        catch (Exception error) when (error is ArgumentException or InvalidOperationException) { return null; }
    }

    /// Returns to the window. Call this while SendCopy is active, because only the active app may activate another one.
    public void Activate() => PInvoke.SetForegroundWindow(_window);

    /// Returns to the window and presses Ctrl+V there. Never sends keys to any other window.
    /// `isReady` tells at the last moment whether the clipboard still has the right content.
    /// False when nothing was pasted, also because the other app runs as administrator.
    public async Task<bool> PasteAsync(Func<bool> isReady)
    {
        Activate();
        // Windows drops the keys without an error.
        if (!AcceptsKeys(_process)) return false;
        for (var attempt = 0; attempt < 25; attempt++)
        {
            // Also gives the window time to return the focus to its text field.
            await Task.Delay(40);
            if (!PInvoke.IsWindow(_window)) return false;
            var active = PInvoke.GetForegroundWindow();
            if (active == _window) return isReady() && PressPaste();
            // When the panel closes, Windows can choose the main window of SendCopy. A window that the user chose stays.
            if (From(active) is null && !active.IsNull) Activate();
        }
        return false;
    }

    /// Windows lets an app type only into apps that do not have more rights than itself.
    internal static bool AcceptsKeys(uint process) => RightsOf(process) is { } other && RightsOf((uint)Environment.ProcessId) is { } own && other <= own;

    /// The integrity level of a process. Null when Windows does not tell it, for example about an administrator.
    private static unsafe uint? RightsOf(uint process)
    {
        var handle = PInvoke.OpenProcess(PROCESS_ACCESS_RIGHTS.PROCESS_QUERY_LIMITED_INFORMATION, false, process);
        if (handle.IsNull) return null;
        HANDLE token = default;
        try
        {
            if (!PInvoke.OpenProcessToken(handle, TOKEN_ACCESS_MASK.TOKEN_QUERY, &token)) return null;
            var data = stackalloc byte[128];
            uint size;
            if (!PInvoke.GetTokenInformation(token, TOKEN_INFORMATION_CLASS.TokenIntegrityLevel, data, 128, &size)) return null;
            var label = ((TOKEN_MANDATORY_LABEL*)data)->Label.Sid;
            return *PInvoke.GetSidSubAuthority(label, (uint)(*PInvoke.GetSidSubAuthorityCount(label) - 1));
        }
        finally
        {
            if (!token.IsNull) PInvoke.CloseHandle(token);
            PInvoke.CloseHandle(handle);
        }
    }

    private static bool PressPaste()
    {
        // The user may still hold Shift from Shift+Enter, and Ctrl+Shift+V is another command.
        var keys = OtherModifiers.Where(k => PInvoke.GetAsyncKeyState((int)k) < 0).Select(k => Key(k, up: true))
            .Concat([Key(VIRTUAL_KEY.VK_CONTROL), Key(VIRTUAL_KEY.VK_V), Key(VIRTUAL_KEY.VK_V, up: true), Key(VIRTUAL_KEY.VK_CONTROL, up: true)]).ToArray();
        return PInvoke.SendInput(keys, Marshal.SizeOf<INPUT>()) == keys.Length;
    }

    private static INPUT Key(VIRTUAL_KEY key, bool up = false)
    {
        var input = new INPUT { type = INPUT_TYPE.INPUT_KEYBOARD };
        input.Anonymous.ki = new() { wVk = key, dwFlags = up ? KEYBD_EVENT_FLAGS.KEYEVENTF_KEYUP : 0 };
        return input;
    }
}
