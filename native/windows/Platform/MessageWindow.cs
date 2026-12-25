using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.DataExchange;
using Windows.Win32.UI.WindowsAndMessaging;

namespace SendCopy.Platform;

/// A hidden window that receives the messages of Windows for the hotkey, the clipboard and the tray icon.
/// Create it on the UI thread. It is also the sign that SendCopy runs already.
public sealed class MessageWindow : IDisposable
{
    private const uint SendFileTag = 0x53434631;
    private const int MaxPathBytes = 32_767 * sizeof(char);
    private readonly SynchronizationContext _context;
    private readonly string _name;
    /// Windows keeps only a pointer to it, so this field must hold it.
    private readonly WNDPROC _procedure;

    /// `name` identifies this app. Two copies of SendCopy with different data have different names.
    public unsafe MessageWindow(string name)
    {
        _context = SynchronizationContext.Current ?? throw new InvalidOperationException("Create the window on the UI thread.");
        (_name, _procedure) = (name, OnMessage);
        var module = (HINSTANCE)PInvoke.GetModuleHandle(default(PCWSTR));
        fixed (char* text = name)
        {
            var type = new WNDCLASSEXW { cbSize = (uint)Marshal.SizeOf<WNDCLASSEXW>(), lpfnWndProc = _procedure, hInstance = module, lpszClassName = text };
            if (PInvoke.RegisterClassEx(type) == 0) throw new System.ComponentModel.Win32Exception();
            // A message-only window would miss the message that the taskbar was created again.
            Handle = PInvoke.CreateWindowEx(WINDOW_EX_STYLE.WS_EX_TOOLWINDOW, text, text, WINDOW_STYLE.WS_POPUP, 0, 0, 0, 0, default, default, module, null);
        }
        if (Handle.IsNull) throw new System.ComponentModel.Win32Exception();
    }

    internal HWND Handle { get; }
    /// Message, wParam and lParam.
    internal event Action<uint, nuint, nint>? Received;
    /// The user started SendCopy again.
    public event Action? ShowRequested;
    public event Action<string>? FileRequested;

    private static uint ShowMessage { get; } = PInvoke.RegisterWindowMessage("SendCopy.Show");

    /// A name for the app that uses this data folder.
    public static string NameFor(string dataFolder) =>
        "SendCopy." + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(Path.GetFullPath(dataFolder).ToUpperInvariant())), 0, 8);

    /// Asks the running app to show its window. False when none runs.
    public static unsafe bool ShowRunning(string name)
    {
        var window = PInvoke.FindWindow(name, null);
        if (window.IsNull) return false;
        uint process;
        PInvoke.GetWindowThreadProcessId(window, &process);
        PInvoke.AllowSetForegroundWindow(process);
        return PInvoke.PostMessage(window, ShowMessage, default, default);
    }

    /// Forwards one Explorer selection to the app that already owns this data folder.
    public static unsafe bool SendFileToRunning(string name, string path)
    {
        var window = PInvoke.FindWindow(name, null);
        if (window.IsNull || path.Length is 0 or > MaxPathBytes / sizeof(char)) return false;
        uint process;
        PInvoke.GetWindowThreadProcessId(window, &process);
        PInvoke.AllowSetForegroundWindow(process);
        fixed (char* text = path)
        {
            var data = new COPYDATASTRUCT { dwData = SendFileTag, cbData = (uint)(path.Length * sizeof(char)), lpData = text };
            nuint accepted;
            return PInvoke.SendMessageTimeout(window, PInvoke.WM_COPYDATA, default, (nint)(&data),
                SEND_MESSAGE_TIMEOUT_FLAGS.SMTO_ABORTIFHUNG | SEND_MESSAGE_TIMEOUT_FLAGS.SMTO_BLOCK, 3000, &accepted).Value != 0
                && accepted != 0;
        }
    }

    public void Dispose()
    {
        PInvoke.DestroyWindow(Handle);
        PInvoke.UnregisterClass(_name, null);
    }

    private unsafe LRESULT OnMessage(HWND window, uint message, WPARAM wParam, LPARAM lParam)
    {
        if (message == PInvoke.WM_COPYDATA)
        {
            if (lParam.Value == 0 || FileRequested is not { } receive) return default;
            var data = (COPYDATASTRUCT*)lParam.Value;
            if (data->dwData != SendFileTag || data->lpData == null || data->cbData == 0 ||
                data->cbData > MaxPathBytes || data->cbData % sizeof(char) != 0) return default;
            // The system-owned buffer is valid only until the window procedure returns.
            var path = new string((char*)data->lpData, 0, (int)(data->cbData / sizeof(char)));
            if (path.Contains('\0') || !Path.IsPathFullyQualified(path)) return default;
            _context.Post(_ => receive(path), null);
            return new LRESULT(1);
        }
        // Registered messages have higher numbers than WM_APP.
        if (message is not (PInvoke.WM_HOTKEY or PInvoke.WM_CLIPBOARDUPDATE or >= PInvoke.WM_APP)) return PInvoke.DefWindowProc(window, message, wParam, lParam);
        // Handled outside this call, because an exception must not cross into Windows.
        _context.Post(_ =>
        {
            if (message == ShowMessage) ShowRequested?.Invoke();
            else Received?.Invoke(message, wParam.Value, lParam.Value);
        }, null);
        return default;
    }
}
