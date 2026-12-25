namespace SendCopy.Session;

internal static class LocalFiles
{
    /// Size of a file that can be sent. A disconnected network drive answers late, so the UI thread does not wait for it.
    public static Task<long> CheckSendableAsync(string path) => Task.Run(() => CheckSendable(path));

    private static long CheckSendable(string path)
    {
        var file = new FileInfo(path);
        if (!file.Exists || file.LinkTarget is not null || file.Length <= 0)
            throw new SessionException($"{file.Name} cannot be sent. Choose non-empty files, not folders.");
        return file.Length;
    }

    /// Adds the Mark of the Web, so that Windows checks the file before it opens it.
    public static void MarkAsDownloaded(string path)
    {
        if (!OperatingSystem.IsWindows()) return;
        try { File.WriteAllText(path + ":Zone.Identifier", "[ZoneTransfer]\r\nZoneId=3\r\n"); }
        // FAT and exFAT have no alternate data streams.
        catch (IOException) { }
    }

    /// The core gives a complete file its final name before it returns, so the app can end before it adds the mark.
    public static void MarkIfComplete(string path, long size)
    {
        try { if (new FileInfo(path) is { Exists: true } file && file.Length == size) MarkAsDownloaded(path); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }
}
