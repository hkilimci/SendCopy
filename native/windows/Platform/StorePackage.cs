using Windows.ApplicationModel;
using Windows.ApplicationModel.Activation;
using Windows.Win32;
using Windows.Win32.Foundation;

namespace SendCopy.Platform;

/// The copy from the Microsoft Store. Windows gives it an identity and keeps what it writes to the registry away from other apps.
public static class StorePackage
{
    public static bool IsCurrent { get; } = HasIdentity();

    /// Windows started the app because the user signed in. The startup task cannot pass an argument on every version of Windows.
    public static bool StartedAtSignIn => IsCurrent && AppInstance.GetActivatedEventArgs()?.Kind == ActivationKind.StartupTask;

    private static unsafe bool HasIdentity()
    {
        uint length = 0;
        return PInvoke.GetCurrentPackageFullName(&length, default) != WIN32_ERROR.APPMODEL_ERROR_NO_PACKAGE;
    }
}
