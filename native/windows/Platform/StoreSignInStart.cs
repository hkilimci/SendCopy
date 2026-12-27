using Windows.ApplicationModel;

namespace SendCopy.Platform;

/// The start at sign-in for the copy from the Microsoft Store. Its package lists this task, see store/AppxManifest.xml.
public sealed class StoreSignInStart : ISignInStart
{
    private const string TaskId = "SendCopyAtSignIn";

    public async Task<bool> IsOnAsync() => IsOn((await StartupTask.GetAsync(TaskId)).State);

    public async Task SetAsync(bool on)
    {
        var task = await StartupTask.GetAsync(TaskId);
        if (!on) task.Disable();
        // Windows does not let an app undo the choice that the user made there.
        else if (!IsOn(await task.RequestEnableAsync())) throw new InvalidOperationException("Windows keeps it off. Switch SendCopy on in Windows Settings > Apps > Startup.");
    }

    private static bool IsOn(StartupTaskState state) => state is StartupTaskState.Enabled or StartupTaskState.EnabledByPolicy;
}
