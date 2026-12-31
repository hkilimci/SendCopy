namespace SendCopy.Session;

/// Reads a state of the core again after each hint. Hints that come while it reads lead to one more reading.
internal sealed class Reading(Func<Task> read)
{
    private bool _isRunning, _again;

    public async Task RunAsync()
    {
        _again = true;
        if (_isRunning) return;
        _isRunning = true;
        try
        {
            while (_again)
            {
                _again = false;
                await read();
            }
        }
        // The next connection or event reads it again.
        catch (CoreFailure) { }
        finally { _isRunning = false; }
    }
}
