using Microsoft.Win32;

namespace SendCopy.Platform;

/// Whether Windows starts the app when the user signs in.
public interface ISignInStart
{
    Task<bool> IsOnAsync();
    Task SetAsync(bool on);
}

/// Starts the app when the user signs in to Windows. Windows keeps this choice: Task Manager lists the same entry.
public sealed class SignInStart(RegistryKey user, string executable) : ISignInStart
{
    /// Windows starts the app with this. Then no window opens.
    public const string Argument = "--at-sign-in";
    internal const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    internal const string ApprovedKey = @"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";
    internal const string Name = "SendCopy";

    private string Command => $"\"{executable}\" {Argument}";

    public bool IsOn
    {
        get
        {
            if (!HasEntry) return false;
            // Task Manager leaves the entry and only marks it here. An odd first byte means that it is off.
            using var approved = user.OpenSubKey(ApprovedKey);
            return approved?.GetValue(Name) is not byte[] { Length: > 0 } mark || mark[0] % 2 == 0;
        }
    }

    private bool HasEntry
    {
        get
        {
            using var run = user.OpenSubKey(RunKey);
            return run?.GetValue(Name) is string;
        }
    }

    public void Set(bool on)
    {
        using var run = user.CreateSubKey(RunKey);
        if (on) run.SetValue(Name, Command);
        else run.DeleteValue(Name, throwOnMissingValue: false);
        // An old mark of Task Manager would keep a new entry off.
        using var approved = user.OpenSubKey(ApprovedKey, writable: true);
        approved?.DeleteValue(Name, throwOnMissingValue: false);
    }

    Task<bool> ISignInStart.IsOnAsync() => Task.FromResult(IsOn);

    Task ISignInStart.SetAsync(bool on)
    {
        Set(on);
        return Task.CompletedTask;
    }

    /// The user can move the folder of the app. The entry then needs the new path.
    public void Refresh()
    {
        if (!HasEntry) return;
        using var run = user.CreateSubKey(RunKey);
        run.SetValue(Name, Command);
    }
}
