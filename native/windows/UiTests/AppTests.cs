using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;
using FlaUI.Core.WindowsAPI;
using Xunit;

namespace SendCopy.UiTests;

/// Uses the real app as a user does. Needs a Windows desktop that nobody uses meanwhile, and the variables
/// SENDCOPY_APP (SendCopy.exe) and SENDCOPY_TEST_BACKEND (the relay). SENDCOPY_SCREENSHOTS is a folder for pictures.
public sealed class AppTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("sendcopy-ui-").FullName;
    private readonly Stack<IDisposable> _open = new();

    public AppTests() => Assert.SkipWhen(Copy.Program is null || Relay.Program is null, "Needs SENDCOPY_APP and SENDCOPY_TEST_BACKEND.");

    public void Dispose()
    {
        while (_open.TryPop(out var item)) item.Dispose();
        try { Directory.Delete(_folder, true); }
        catch (IOException) { /* The system deletes temporary files later. */ }
    }

    private T Use<T>(T item) where T : IDisposable
    {
        _open.Push(item);
        return item;
    }

    private Copy Start(string name) => Use(new Copy(Path.Combine(_folder, name)));

    [Fact]
    public void Shortcut_pastes_an_earlier_item_into_the_active_app()
    {
        var app = Start("a");
        app.Main.Find("History", ControlType.ListItem);
        var notepad = Use(new Notepad());
        notepad.Copy("first text");
        app.Main.Find("first text");
        notepad.Copy("second text");
        app.Main.Find("second text");
        app.Open("History").Check("history");

        notepad.Clear();
        Ui.Press(VirtualKeyShort.CONTROL, VirtualKeyShort.SHIFT, VirtualKeyShort.OEM_7);
        app.Panel.Find("first text");
        app.Panel.Check("panel");
        Ui.Press(VirtualKeyShort.TAB);
        app.Panel.Check("panel-preview");
        Ui.Press(VirtualKeyShort.DOWN);
        Ui.Press(VirtualKeyShort.ENTER);
        Ui.Until(() => notepad.Text == "first text", "the pasted text");
        Ui.Until(() => !app.Shows("SendCopy panel"), "closed panel");

        // Pasting does not change the order, so the newest item still has number 1.
        notepad.Clear();
        Ui.Press(VirtualKeyShort.CONTROL, VirtualKeyShort.SHIFT, VirtualKeyShort.OEM_7);
        app.Panel.Find("second text");
        Ui.Press(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_1);
        Ui.Until(() => notepad.Text == "second text", "the pasted second text");

        Ui.Press(VirtualKeyShort.CONTROL, VirtualKeyShort.SHIFT, VirtualKeyShort.OEM_7);
        app.Panel.Find("first text");
        Ui.Press(VirtualKeyShort.ESCAPE);
        Ui.Until(() => !app.Shows("SendCopy panel"), "panel closed with Esc");
        Assert.Equal("second text", notepad.Text);
    }

    [Fact]
    public void Closed_window_opens_again_with_a_second_start()
    {
        var app = Start("a");
        app.Main.Close();
        Ui.Until(() => !app.Shows("SendCopy"), "hidden window");
        app.StartAgain();
        app.Main.Find("History", ControlType.ListItem);
        Assert.True(app.IsRunning);
    }

    [Fact]
    public void Pages_fit_in_a_wide_window()
    {
        var app = Start("a");
        app.Main.Find("History", ControlType.ListItem);
        Use(new Notepad()).Copy("some text");
        app.Main.Find("some text");
        app.Main.Patterns.Window.Pattern.SetWindowVisualState(WindowVisualState.Maximized);
        foreach (var page in new[] { "History", "Devices", "Transfers", "Settings" }) app.Open(page).Check("wide-" + page.ToLowerInvariant());
    }

    [Fact]
    public void Tray_icon_opens_the_panel_and_quits()
    {
        var app = Start("a");
        app.Main.Find("History", ControlType.ListItem);
        var notepad = Use(new Notepad());
        notepad.Copy("kept text");
        app.Main.Find("kept text");
        notepad.Clear();
        Ui.Until(() => notepad.Text.Length == 0, "empty Notepad before the tray paste");
        app.Tray(Copy.Click);
        app.Panel.Find("Paste", ControlType.Button);
        app.Panel.Check("panel-tray");
        app.Tray(Copy.Click);
        Ui.Until(() => !app.Shows("SendCopy panel"), "closed panel");

        // It pastes into the app that was used before the click.
        notepad.Activate();
        // The panel ignores a click right after it closed.
        Thread.Sleep(500);
        app.Tray(Copy.Click);
        // UI Automation Invoke does not give the panel foreground rights. A physical
        // click does, so the panel can return focus to the previous editor.
        var panel = app.Panel;
        panel.Find("kept text");
        panel.Find("Paste", ControlType.Button).Click();
        Ui.Until(() => !app.Shows("SendCopy panel"), "panel closed after Paste");
        Ui.Until(() => notepad.Text == "kept text", "the text pasted from the tray icon");
        app.Tray(Copy.RightClick);
        app.Choose("Quit SendCopy");
        Assert.Equal(0, app.WaitForExit());

        // Only the first start opens the window.
        app.Restart();
        Ui.Until(() => app.HasTray, "the running app");
        Assert.False(app.Shows("SendCopy"));
        app.Tray(Copy.Click);
        app.Panel.Find("kept text");
    }

    [Fact]
    public void Preview_shows_files_and_pictures()
    {
        var app = Start("a");
        app.Main.Find("History", ControlType.ListItem);
        var file = Path.Combine(_folder, "note.txt");
        File.WriteAllText(file, "hello");
        Ui.CopyFile(file);
        app.Open("History").Find("note.txt", ControlType.ListItem).Patterns.SelectionItem.Pattern.Select();
        Assert.StartsWith("5 bytes · ", app.Main.Read("FileDetail"));
        app.Main.Check("preview-file");
        File.Delete(file);
        Ui.CopyPicture(3000, 1500);
        app.Main.Find("Clipboard image", ControlType.ListItem).Patterns.SelectionItem.Pattern.Select();
        // All of it is visible, although it is larger than the window.
        var picture = app.Main.Find("Picture of the item");
        Ui.Until(() => picture.BoundingRectangle is { Width: > 100 } shown && app.Main.BoundingRectangle.Contains(shown) && Math.Abs(shown.Width - 2 * shown.Height) <= 2, "the complete picture");
        app.Main.Check("preview-picture");
    }

    [Fact]
    public void Two_devices_pair_and_send()
    {
        var relay = Use(new Relay(_folder));
        var a = Start("a");
        // The first app gets the shortcut.
        a.Main.Find("History", ControlType.ListItem);
        var b = Start("b");
        var settings = b.Open("Settings");
        settings.Find("Another app uses this shortcut. Choose another one.");
        settings.Check("settings");
        b.Open("History").Push("Pause recording");
        foreach (var app in new[] { a, b }) app.Connect(relay);

        var devices = a.Open("Devices");
        devices.Check("devices-new");
        devices.Push("Create group");
        devices.Find("Leave group");
        devices.Push("Add a device");
        var code = devices.Read("GroupWords");
        devices.Find("QR code of the group");
        devices.Check("add-device");
        devices.Push("Copy words");
        devices.Find("Copied");
        devices.Push("Done");
        Assert.False(a.Open("History").Has(code));

        var join = b.Open("Devices");
        // A pasted code fills all boxes.
        join.Enter("Word 1 of 4", code);
        Ui.Until(() => join.Find("Word 4 of 4", ControlType.Edit).AsTextBox().Text == code.Split('-')[3], "the last word");
        join.Check("join-group");
        join.Push("Join");
        join.Find("Waiting for the other device…");
        join.Check("join-waiting");
        devices = a.Open("Devices");
        devices.Find("A new device wants to join your group");
        devices.Check("join-request");
        devices.Push("Open");
        // The user reads the number on one PC and types it on the other one.
        var number = join.Read("SecurityNumber");
        b.Open("Devices").Check("security-number");
        devices.Find($"Type the number that {Environment.MachineName} shows");
        devices.Enter("Number of the other device", number);
        a.Open("Devices").Check("enter-number");
        devices.Push("Continue");
        join.Find("Did the other device accept the number?");
        b.Open("Devices").Check("confirm-number");
        join.Push("Yes");
        join.Find("Send files…");
        devices.Find("Send files…");
        devices.Find($"{Environment.MachineName} joined your group.");
        a.Open("Devices").Check("devices");
        devices.Push("OK");

        // From the history of A to the group.
        Use(new Notepad()).Copy("text for the other device");
        var history = a.Open("History");
        history.Find("text for the other device", ControlType.ListItem).Patterns.SelectionItem.Pattern.Select();
        history.Push("Send");
        a.Choose(Environment.MachineName);
        // Nobody has to answer in a group.
        b.Open("History").Find("text for the other device");

        // With a code, which is only for devices outside the group.
        join = b.Open("Devices");
        join.Push("Leave group");
        join.Find("To come back, this PC has to join it again like a new device.");
        Ui.Picture("leave-group");
        join.Push("Leave");
        join.Find("Create group");
        var transfers = a.Open("Transfers");
        transfers.Push("Latest clipboard item");
        var digits = transfers.Read("OneTimeCode");
        transfers.Find("QR code of the one-time code");
        transfers.Check("one-time-code");
        var incoming = b.Open("Transfers");
        incoming.Enter("Receive", digits);
        incoming.Push("Receive");
        transfers.Enter("Number of the other device", incoming.Read("SecurityNumber"));
        transfers.Push("Continue");
        incoming.Push("Yes");
        // The code was used, so the next one can be created.
        a.Main.Find("Latest clipboard item");
        a.Main.Find("No open transfers.");
        b.Main.Find("No open transfers.");
        a.Main.Find("Recent transfers");
        b.Main.Find("Recent transfers");

        // Each device decides alone, so sending works only after both have saved the other one.
        incoming.Find($"Save {Environment.MachineName}?");
        incoming.Check("transfers");
        incoming.Push("Save");
        var known = b.Open("Devices");
        known.Find("Send with code…");
        a.Open("Transfers").Push("Save");
        known = b.Open("Devices");
        known.Find("Send files…");
        known.Push("Settings of this device");
        known.Find("When it sends to this PC", ControlType.ComboBox);
        known.Check("known-device");
    }

    [Fact]
    public void Damaged_keys_lead_to_a_question()
    {
        var relay = Use(new Relay(_folder));
        var app = Start("a");
        app.Main.Find("History", ControlType.ListItem);
        app.Connect(relay);
        app.Tray(Copy.RightClick);
        app.Choose("Quit SendCopy");
        Assert.Equal(0, app.WaitForExit());
        File.WriteAllText(Path.Combine(_folder, "a", "data", "core", "state.sealed"), "damaged");
        app.Restart();
        Ui.Until(() => app.HasTray, "the running app");
        app.StartAgain();
        var devices = app.Open("Devices");
        devices.Find("Start again", ControlType.Button);
        devices.Check("damaged-keys");
        devices.Push("Start again");
        devices.Find("Create group");
    }
}
