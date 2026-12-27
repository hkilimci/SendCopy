using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using SendCopy.Platform;

namespace SendCopy.App;

public static class Program
{
    private static string? DataOverride { get; } = Environment.GetEnvironmentVariable("SENDCOPY_DATA");
    internal static bool UsesDefaultData => string.IsNullOrEmpty(DataOverride);
    /// Tests and a second copy on the same PC can use another folder.
    public static string DataFolder { get; } = DataOverride is { Length: > 0 } folder
        ? Path.GetFullPath(folder)
        : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SendCopy");

    [STAThread]
    private static void Main(string[] args)
    {
        if (args is [ExplorerMenu.RemoveArgument])
        {
            try { ExplorerMenu.Remove(); }
            catch (Exception error) { Desktop.ShowError(error.Message); }
            return;
        }
        var file = args is [ExplorerMenu.FileArgument, var path] && Path.IsPathFullyQualified(path) ? path : null;
        var isAtSignIn = args is [SignInStart.Argument] || StorePackage.StartedAtSignIn;
        // Two apps with the same data would destroy each other's files.
        var name = MessageWindow.NameFor(DataFolder);
        using var running = new Mutex(true, @"Local\" + name, out var isFirst);
        if (!isFirst)
        {
            if (isAtSignIn) return;
            if (file is null) MessageWindow.ShowRunning(name);
            else
            {
                // A second Explorer invocation can arrive before the first UI has created its window.
                var started = System.Diagnostics.Stopwatch.StartNew();
                while (!MessageWindow.SendFileToRunning(name, file))
                {
                    if (started.Elapsed >= TimeSpan.FromSeconds(5))
                    {
                        Desktop.ShowError("SendCopy could not open this file. Try again once SendCopy is ready.");
                        break;
                    }
                    Thread.Sleep(100);
                }
            }
            return;
        }
        WinRT.ComWrappersSupport.InitializeComWrappers();
        Application.Start(start =>
        {
            SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
            new App(file, isAtSignIn);
        });
    }
}
