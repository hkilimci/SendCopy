namespace SendCopy.Presentation;

/// What the app is doing now, and something that the user should know. Both go away by themselves,
/// so that nothing is shown while everything is fine.
public sealed class Activity(TimeProvider time) : Observable
{
    private static readonly TimeSpan ReadingTime = TimeSpan.FromSeconds(8);

    private string? _label, _notice;
    private DateTimeOffset _noticeEnd;

    /// The message comes first, because it is the shorter one.
    public string Status => _notice ?? _label ?? "";
    public bool HasStatus => _notice is not null || IsBusy;
    public bool HasNotice => _notice is not null;
    public bool IsBusy => _label is not null;
    public bool IsIdle => !IsBusy;

    /// Shows a message until the user has read it. With `stays` it waits for the user to close it.
    public void Note(string message, bool stays = false)
    {
        _noticeEnd = stays ? DateTimeOffset.MaxValue : time.GetUtcNow() + ReadingTime;
        Show(_label, message);
    }

    public void CloseNotice() => Show(_label, null);

    /// Runs one longer action at a time. A failure becomes a message. Returns whether the action succeeded.
    public async Task<bool> RunAsync(string label, Func<Task> action)
    {
        if (IsBusy)
        {
            Note("Wait until the current action is finished.");
            return false;
        }
        // A new attempt makes the last message old.
        Show(label, _noticeEnd == DateTimeOffset.MaxValue ? _notice : null);
        try
        {
            await action();
            return true;
        }
        catch (Exception error)
        {
            Note(error.Message);
            return false;
        }
        finally { Show(null, _notice); }
    }

    /// For actions that finish at once.
    public bool Try(Action action)
    {
        try { action(); }
        catch (Exception error)
        {
            Note(error.Message);
            return false;
        }
        return true;
    }

    internal void Tick()
    {
        if (HasNotice && time.GetUtcNow() >= _noticeEnd) CloseNotice();
    }

    private void Show(string? label, string? notice)
    {
        if ((label, notice) == (_label, _notice)) return;
        (_label, _notice) = (label, notice);
        // The text comes last, because a screen reader reads only a change of visible text.
        foreach (var name in new[] { nameof(HasStatus), nameof(HasNotice), nameof(IsBusy), nameof(IsIdle), nameof(Status) }) Raise(name);
    }
}
