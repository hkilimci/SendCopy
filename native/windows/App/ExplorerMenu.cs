using Microsoft.Win32;

namespace SendCopy.App;

/// A per-user file verb for the portable app.
internal static class ExplorerMenu
{
    internal const string FileArgument = "--send-file";
    internal const string RemoveArgument = "--remove-explorer-menu";
    private const string VerbKey = @"Software\Classes\*\shell\SendCopy";

    internal static void Register()
    {
        var executable = Environment.ProcessPath ?? throw new InvalidOperationException("SendCopy executable path is unavailable.");
        using var verb = Registry.CurrentUser.CreateSubKey(VerbKey);
        verb.SetValue("", "SendCopy");
        verb.SetValue("Icon", $"\"{executable}\",0");
        // Explorer starts the command once per file in a multi-file selection.
        verb.SetValue("MultiSelectModel", "Document");
        using var command = verb.CreateSubKey("command");
        command.SetValue("", $"\"{executable}\" {FileArgument} \"%1\"");
    }

    internal static void Remove() => Registry.CurrentUser.DeleteSubKeyTree(VerbKey, throwOnMissingSubKey: false);
}
