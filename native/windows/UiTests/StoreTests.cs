using System.Diagnostics;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;
using Microsoft.Win32;
using Xunit;

namespace SendCopy.UiTests;

/// Uses the installed package for the Microsoft Store. SENDCOPY_STORE_FAMILY is its package family name.
public sealed class StoreTests : IDisposable
{
    private static readonly string? Family = Environment.GetEnvironmentVariable("SENDCOPY_STORE_FAMILY");

    public StoreTests() => Assert.SkipWhen(Family is null, "Needs SENDCOPY_STORE_FAMILY.");

    public void Dispose()
    {
        foreach (var process in Process.GetProcessesByName("SendCopy")) using (process) process.Kill();
    }

    /// Only the start menu gives the app its identity.
    private static void Start() => Process.Start("explorer.exe", $@"shell:AppsFolder\{Family}!SendCopy").Dispose();

    private static Window Main => Ui.Wait(() => Process.GetProcessesByName("SendCopy")
        .SelectMany(p => Ui.Automation.GetDesktop().FindAllChildren(c => c.ByProcessId(p.Id)))
        .FirstOrDefault(w => w.Name == "SendCopy"), "the window of the package", 60).AsWindow();

    /// Where Windows keeps the choice for a package: 2 is on, 0 is off.
    private static object? TaskState()
    {
        using var key = Registry.CurrentUser.OpenSubKey($@"Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData\{Family}\SendCopyAtSignIn");
        return key?.GetValue("State");
    }

    [Fact]
    public void Package_opens_and_starts_at_sign_in_when_the_user_wants_it()
    {
        Start();
        var main = Main;
        main.SetForeground();
        main.Find("History", ControlType.ListItem);
        main.Check("store-history");
        main.Find("Settings", ControlType.ListItem).Patterns.SelectionItem.Pattern.Select();
        var toggle = main.Find("Start at sign-in", ControlType.Button).Patterns.Toggle.Pattern;
        Assert.Equal(ToggleState.Off, toggle.ToggleState.Value);

        toggle.Toggle();
        Ui.Until(() => TaskState() is 2, "the startup task that is on");
        Assert.Equal(ToggleState.On, toggle.ToggleState.Value);
        main.Check("store-settings");
        toggle.Toggle();
        Ui.Until(() => TaskState() is not 2, "the startup task that is off");
        Assert.Equal(ToggleState.Off, toggle.ToggleState.Value);

        using var menu = Registry.CurrentUser.OpenSubKey(@"Software\Classes\*\shell\SendCopy");
        Assert.Null(menu);
    }
}
