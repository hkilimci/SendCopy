using System.Diagnostics;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Capturing;
using FlaUI.Core.Definitions;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using FlaUI.UIA3;
using Keyboard = FlaUI.Core.Input.Keyboard;
using SendCopy.Platform;

namespace SendCopy.UiTests;

public static class Ui
{
    public static readonly UIA3Automation Automation = new();
    /// The invisible frame of a window, and some space inside it.
    private const int Margin = 14;
    private static readonly string[] AtTheEdge = ["Minimize", "Maximize", "Restore", "Close", "Text of the item"];
    private static readonly string? Pictures = Environment.GetEnvironmentVariable("SENDCOPY_SCREENSHOTS");

    /// Repeats until it finds something. A test must not depend on the speed of the PC.
    public static T Wait<T>(Func<T?> find, string what, int seconds = 20) where T : class
    {
        for (var end = DateTime.UtcNow.AddSeconds(seconds); ; Thread.Sleep(100))
        {
            var reason = "";
            try
            {
                if (find() is { } found) return found;
            }
            // The element disappeared while it was read.
            catch (Exception error) when (error is COMException or FlaUI.Core.Exceptions.PropertyNotSupportedException or TimeoutException) { reason = $" ({error.Message})"; }
            if (DateTime.UtcNow < end) continue;
            Picture("failure");
            throw new Xunit.Sdk.XunitException($"Not found: {what}{reason}");
        }
    }

    public static void Until(Func<bool> condition, string what, int seconds = 20) => Wait(() => condition() ? "" : null, what, seconds);

    public static void Picture(string name)
    {
        if (Pictures is null) return;
        Directory.CreateDirectory(Pictures);
        // The end of animations.
        Thread.Sleep(500);
        Capture.Screen().ToFile(Path.Combine(Pictures, name + ".png"));
    }

    /// Takes a picture and checks that nothing is cut off at the sides. A control that is only partly visible still works for a test, but not for a user.
    public static void Check(this Window window, string name)
    {
        Picture(name);
        var frame = window.BoundingRectangle;
        var controls = window.FindAllDescendants(c => c.ByControlType(ControlType.Button).Or(c.ByControlType(ControlType.Edit)).Or(c.ByControlType(ControlType.ComboBox)))
            .Where(e => e.Parent?.Properties.ControlType.ValueOrDefault != ControlType.ScrollBar)
            // Parts of the title bar do not support all properties.
            .Select(e => (Name: e.Properties.Name.ValueOrDefault ?? "", Bounds: e.Properties.BoundingRectangle.ValueOrDefault, IsHidden: e.Properties.IsOffscreen.ValueOrDefault))
            .Where(e => !e.IsHidden && !e.Bounds.IsEmpty && !AtTheEdge.Contains(e.Name)).ToList();
        Xunit.Assert.NotEmpty(controls);
        var cut = controls.Where(e => e.Bounds.Left < frame.Left || e.Bounds.Right > frame.Right - Margin).ToList();
        Xunit.Assert.True(cut.Count == 0, $"Cut off in '{name}', window {frame}: {string.Join(", ", cut.Select(e => $"'{e.Name}' {e.Bounds}"))}");
    }

    public static void Press(params VirtualKeyShort[] keys)
    {
        Keyboard.TypeSimultaneously(keys);
        FlaUI.Core.Input.Wait.UntilInputIsProcessed();
        Thread.Sleep(150);
    }

    /// Copies a file as Explorer does.
    public static void CopyFile(string file) => PowerShell($"Set-Clipboard -LiteralPath '{file}'");

    public static void CopyPicture(int width, int height) =>
        PowerShell($"Add-Type -AssemblyName System.Windows.Forms, System.Drawing; [Windows.Forms.Clipboard]::SetImage((New-Object Drawing.Bitmap {width}, {height}))");

    private static void PowerShell(string command)
    {
        // Another program can have the clipboard open in this moment.
        for (var attempt = 1; ; attempt++)
        {
            using var process = Process.Start(new ProcessStartInfo("powershell.exe") { ArgumentList = { "-NoProfile", "-STA", "-Command", "$ErrorActionPreference = 'Stop'; " + command }, CreateNoWindow = true })!;
            process.WaitForExit();
            if (process.ExitCode == 0) return;
            Xunit.Assert.True(attempt < 4, $"'{command}' ends with {process.ExitCode}");
            Thread.Sleep(500);
        }
    }

    public static AutomationElement Find(this AutomationElement root, string name, ControlType? type = null) =>
        Wait(() => root.Look(name, type), $"{type} '{name}'");

    /// A text that changes, so the app gives it an ID.
    public static string Read(this AutomationElement root, string id) =>
        Wait(() => root.FindFirstDescendant(c => c.ByAutomationId(id))?.Name is { Length: > 0 } text ? text : null, id);

    public static bool Has(this AutomationElement root, string name) => root.Look(name, null) is not null;

    /// Only what the user can see. The app keeps hidden parts in memory.
    private static AutomationElement? Look(this AutomationElement root, string name, ControlType? type) =>
        root.FindAllDescendants(c => type is { } t ? c.ByName(name).And(c.ByControlType(t)) : c.ByName(name)).FirstOrDefault(e => !e.IsOffscreen);

    public static void Push(this AutomationElement root, string button)
    {
        var found = Wait(() => root.Look(button, ControlType.Button) is { IsEnabled: true } e ? e : null, $"button '{button}'");
        found.AsButton().Invoke();
    }

    public static void Enter(this AutomationElement root, string box, string text) => root.Find(box, ControlType.Edit).AsTextBox().Text = text;
}

/// One running SendCopy with its own data.
public sealed class Copy : IDisposable
{
    public static readonly string? Program = Environment.GetEnvironmentVariable("SENDCOPY_APP");
    /// What the taskbar tells the app.
    public const int Click = 0x400, RightClick = 0x7B;
    private const uint TrayMessage = 0x8001;
    private readonly string _data;
    private Process _process;

    public Copy(string data)
    {
        _data = data;
        _process = Start();
    }

    private Process Start() => Process.Start(new ProcessStartInfo(Program!) { Environment = { ["SENDCOPY_DATA"] = _data } })!;

    public void Restart()
    {
        _process.Dispose();
        _process = Start();
    }

    /// Starts the program while it runs already.
    public void StartAgain()
    {
        using var second = Start();
        Xunit.Assert.True(second.WaitForExit(20_000), "The second start did not end.");
    }

    public int WaitForExit()
    {
        Xunit.Assert.True(_process.WaitForExit(20_000), "SendCopy did not quit.");
        return _process.ExitCode;
    }

    public bool IsRunning => !_process.HasExited;
    public bool HasTray => FindWindow(MessageWindow.NameFor(_data), null) != 0;

    /// Tests cannot click the icon reliably, because Windows can hide it. This sends the same message.
    public void Tray(int action) => Xunit.Assert.True(PostMessage(FindWindow(MessageWindow.NameFor(_data), null), TrayMessage, (700 << 16) | 900, (1 << 16) | action));

    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern nint FindWindow(string type, string? title);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool PostMessage(nint window, uint message, nint wParam, nint lParam);

    public Window Main => Window("SendCopy");
    public Window Panel => Window("SendCopy panel");
    public bool Shows(string title) => Windows().Any(w => w.Name == title);

    private Window Window(string title) => Ui.Wait(() => Windows().FirstOrDefault(w => w.Name == title), $"window '{title}'").AsWindow();

    private IEnumerable<AutomationElement> Windows()
    {
        Xunit.Assert.True(IsRunning, "SendCopy has stopped.");
        return Ui.Automation.GetDesktop().FindAllChildren(c => c.ByProcessId(_process.Id));
    }

    public Window Open(string page)
    {
        var main = Main;
        main.SetForeground();
        main.Find(page, ControlType.ListItem).Patterns.SelectionItem.Pattern.Select();
        return main;
    }

    /// Uses this relay. The other choice is the relay of SendCopy, which no test may use.
    public void Connect(Relay relay)
    {
        var page = Open("Settings");
        page.Find("Relay", ControlType.ComboBox).Focus();
        Ui.Press(VirtualKeyShort.DOWN);
        page.Enter("Address", relay.Address);
        page.Push("Connect");
        page.Find("Disconnect");
    }

    /// A menu is a window of its own.
    public void Choose(string item) =>
        Ui.Wait(() => Windows().Select(w => w.FindFirstDescendant(c => c.ByName(item).And(c.ByControlType(ControlType.MenuItem)))).FirstOrDefault(e => e is not null), $"menu item '{item}'")
            .AsMenuItem().Invoke();

    public void Dispose()
    {
        if (IsRunning) _process.Kill();
        _process.WaitForExit();
        _process.Dispose();
        var crash = Path.Combine(_data, "crash.log");
        if (File.Exists(crash)) throw new Xunit.Sdk.XunitException("SendCopy wrote a crash log: " + File.ReadAllText(crash));
    }
}

/// Another app that the user works in.
public sealed class Notepad : IDisposable
{
    private readonly Process _process = Process.Start("notepad.exe");

    private Window Window => Ui.Wait(() => Ui.Automation.GetDesktop().FindFirstChild(c => c.ByProcessId(_process.Id)), "Notepad").AsWindow();
    private AutomationElement Editor => Ui.Wait(() => Window.FindFirstDescendant(c => c.ByControlType(ControlType.Document).Or(c.ByControlType(ControlType.Edit))), "the text of Notepad");

    public string Text => Editor.Patterns.Text.Pattern.DocumentRange.GetText(-1).TrimEnd('\r', '\n');

    public void Activate()
    {
        Window.SetForeground();
        Editor.Focus();
        Thread.Sleep(200);
    }

    public void Place(System.Drawing.Rectangle place)
    {
        Activate();
        Window.Patterns.Transform.Pattern.Move(place.X, place.Y);
        Window.Patterns.Transform.Pattern.Resize(place.Width, place.Height);
    }

    /// Replaces the text and copies it, as a user does.
    public void Copy(string text)
    {
        Activate();
        Ui.Press(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_A);
        Keyboard.Type(text);
        Ui.Press(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_A);
        Ui.Press(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_C);
    }

    public void Clear()
    {
        Activate();
        Ui.Press(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_A);
        Ui.Press(VirtualKeyShort.DELETE);
    }

    public void Dispose()
    {
        _process.Kill();
        _process.WaitForExit();
        _process.Dispose();
    }
}

/// The relay of this repository.
public sealed class Relay : IDisposable
{
    public static readonly string? Program = Environment.GetEnvironmentVariable("SENDCOPY_TEST_BACKEND");
    private const int Port = 9317;
    private readonly Process _process;

    public Relay(string folder)
    {
        _process = Process.Start(new ProcessStartInfo(Program!)
        {
            WorkingDirectory = folder, CreateNoWindow = true,
            Environment = { ["HOST"] = "127.0.0.1", ["PORT"] = $"{Port}", ["DB_PATH"] = Path.Combine(folder, "relay.db") },
        })!;
        Ui.Until(() =>
        {
            using var client = new TcpClient();
            try { client.Connect("127.0.0.1", Port); }
            catch (SocketException) { return false; }
            return true;
        }, "the relay");
    }

    public string Address => $"http://127.0.0.1:{Port}";

    public void Dispose()
    {
        _process.Kill();
        _process.WaitForExit();
        _process.Dispose();
    }
}
