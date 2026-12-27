using System.Drawing;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Capturing;
using FlaUI.Core.Definitions;
using FlaUI.Core.WindowsAPI;
using Xunit;

namespace SendCopy.UiTests;

/// Takes the pictures for the page in the Microsoft Store. SENDCOPY_LISTING is the folder for them.
public sealed class ListingTests : IDisposable
{
    private static readonly string? Pictures = Environment.GetEnvironmentVariable("SENDCOPY_LISTING");
    /// The invisible frame that Windows puts around a window for the mouse.
    private const int Frame = 8;
    private static readonly Rectangle Place = new(328, 90, 1264, 796);
    private readonly string _folder = Directory.CreateTempSubdirectory("sendcopy-listing-").FullName;
    private readonly Stack<IDisposable> _open = new();

    public ListingTests() => Assert.SkipWhen(Pictures is null || Copy.Program is null || Relay.Program is null, "Needs SENDCOPY_LISTING, SENDCOPY_APP and SENDCOPY_TEST_BACKEND.");

    public void Dispose()
    {
        while (_open.TryPop(out var item)) item.Dispose();
    }

    private T Use<T>(T item) where T : IDisposable
    {
        _open.Push(item);
        return item;
    }

    private static void Arrange(Window window)
    {
        window.Patterns.Transform.Pattern.Move(Place.X, Place.Y);
        window.Patterns.Transform.Pattern.Resize(Place.Width, Place.Height);
    }

    private static void Save(string name)
    {
        Directory.CreateDirectory(Pictures!);
        FlaUI.Core.Input.Mouse.Position = new(5, 5);
        // The end of animations.
        Thread.Sleep(900);
        Capture.Rectangle(new(Place.X + Frame, Place.Y + 1, Place.Width - 2 * Frame, Place.Height - Frame - 1)).ToFile(Path.Combine(Pictures!, name + ".png"));
    }

    [Fact]
    public void Pictures_for_the_store()
    {
        var relay = Use(new Relay(_folder));
        var a = Use(new Copy(Path.Combine(_folder, "a")));
        a.Main.Find("History", ControlType.ListItem);
        var b = Use(new Copy(Path.Combine(_folder, "b")));
        b.Open("History").Push("Pause recording");
        foreach (var (app, name) in new[] { (a, "Laptop"), (b, "Office PC") })
        {
            Arrange(app.Main);
            var page = app.Open("Settings");
            page.Find("Relay", ControlType.ComboBox).Focus();
            Ui.Press(VirtualKeyShort.DOWN);
            page.Enter("Address", relay.Address);
            page.Push("Connect");
            page.Find("Disconnect");
            page.Enter("Device name", name);
            page.Push("Save");
        }

        var devices = a.Open("Devices");
        devices.Push("Create group");
        devices.Find("Leave group");
        devices.Push("Show QR code");
        var code = devices.Read("PairingCode");
        Save("04_Pairing");
        devices.Push("Done");
        var join = b.Open("Devices");
        join.Enter("Word 1 of 4", code);
        join.Push("Join");
        devices = a.Open("Devices");
        devices.Push("Accept");
        devices.Find("Send files…");
        Save("02_Devices");

        a.Open("History");
        var notepad = Use(new Notepad());
        var report = Path.Combine(_folder, "Quarterly report.pdf");
        File.WriteAllBytes(report, new byte[2_400_000]);
        foreach (var text in new[] { "Meeting moved to 14:30, room 4B", "https://learn.microsoft.com/windows", "Thank you for your order. It ships on Monday." })
        {
            notepad.Copy(text);
            a.Main.Find(text);
        }
        Ui.CopyFile(report);
        var file = a.Open("History").Find("Quarterly report.pdf", ControlType.ListItem);
        file.Patterns.SelectionItem.Pattern.Select();
        a.Main.Push("Send");
        a.Choose("Office PC");
        b.Open("Transfers").Find("Recent transfers");
        a.Open("Transfers").Find("Recent transfers");
        Save("03_Transfers");

        notepad.Copy("Notes for the launch: check the slides, call the printer, send the invitations.");
        var history = a.Open("History");
        history.Find("Notes for the launch: check the slides, call the printer, send the invitations.", ControlType.ListItem).Patterns.SelectionItem.Pattern.Select();
        Save("01_History");

        b.Main.Close();
        a.Main.Close();
        notepad.Place(Place);
        Ui.Press(VirtualKeyShort.CONTROL, VirtualKeyShort.SHIFT, VirtualKeyShort.OEM_7);
        a.Panel.Find("Meeting moved to 14:30, room 4B");
        Save("05_Panel");
    }
}
