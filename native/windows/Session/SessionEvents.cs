using SendCopy.Domain;

namespace SendCopy.Session;

/// How the session informs the UI. Both events arrive on the UI thread.
public sealed class SessionEvents
{
    /// Some state changed. The state objects are immutable, so a view compares references to see what is new.
    public event Action? Changed;
    /// Something that happened in the background and that the user should know, above all a problem.
    public event Action<string>? Notice;
    /// Clipboard content from another device is in the history now.
    public event Action<ClipEntry>? ClipReceived;
    /// A verification code from a phone. It must not enter the history.
    public event Action<VerificationCode>? CodeReceived;

    internal void Change() => Changed?.Invoke();
    internal void Notify(string message) => Notice?.Invoke(message);
    internal void Receive(ClipEntry entry) => ClipReceived?.Invoke(entry);
    internal void Receive(VerificationCode code) => CodeReceived?.Invoke(code);

    /// Reports the failure of work that no caller waits for.
    internal async void Watch(Task work, string problem = "")
    {
        try { await work; }
        catch (Exception error) { Notify(problem + error.Message); }
    }
}
