using System.Diagnostics;
using System.Text.Json;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;
using FlaUI.Core.Input;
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
    public async Task Package_opens_and_starts_at_sign_in_when_the_user_wants_it()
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
        await CheckAgentAlias(main);
    }

    private static async Task CheckAgentAlias(Window main)
    {
        // The agent settings are below the fold on the Windows runner. Scroll
        // inside Settings, keeping the same visibility checks as for other controls.
        var start = main.Find("Start at sign-in", ControlType.Button).BoundingRectangle;
        Mouse.Position = new(start.Left + start.Width / 2, start.Top + start.Height / 2);
        Mouse.Scroll(-30);
        var toggle = main.Find("Let AI agents send to my devices", ControlType.Button).Patterns.Toggle.Pattern;
        Assert.Equal(ToggleState.Off, toggle.ToggleState.Value);
        var alias = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Microsoft", "WindowsApps", "sendcopy-mcp.exe");
        using var helper = Process.Start(new ProcessStartInfo(alias)
        {
            UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true, CreateNoWindow = true,
        })!;
        // An unknown transfer has a distinct answer even with no relay or real devices.
        async Task<string> Ask(int id)
        {
            var request = new { jsonrpc = "2.0", id, method = "tools/call",
                @params = new { name = "transfer_status", arguments = new { transfer_id = "store-test" } } };
            await helper.StandardInput.WriteLineAsync(JsonSerializer.Serialize(request));
            var line = await helper.StandardOutput.ReadLineAsync().WaitAsync(TimeSpan.FromSeconds(20));
            var response = JsonSerializer.Deserialize<JsonElement>(line!);
            Assert.Equal(id, response.GetProperty("id").GetInt32());
            return response.GetProperty("result").GetProperty("content")[0].GetProperty("text").GetString()!;
        }
        try
        {
            Assert.StartsWith("SendCopy does not answer.", await Ask(1));
            toggle.Toggle();
            Ui.Until(() => toggle.ToggleState.Value == ToggleState.On, "agents switched on");
            Mouse.Scroll(-10);
            main.Find("Copy Claude Desktop config", ControlType.Button);
            Assert.StartsWith("SendCopy does not know this transfer", await Ask(2));
            toggle.Toggle();
            Ui.Until(() => toggle.ToggleState.Value == ToggleState.Off, "agents switched off");
            Assert.StartsWith("SendCopy does not answer.", await Ask(3));
        }
        finally
        {
            helper.StandardInput.Close();
            if (!helper.HasExited) helper.Kill();
            await helper.WaitForExitAsync();
        }
    }
}
