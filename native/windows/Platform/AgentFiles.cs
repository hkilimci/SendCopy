using SendCopy.Session;
using Windows.Win32;

namespace SendCopy.Platform;

/// Authorize an open file, never a path that the core will open again later.
internal static class AgentFiles
{
    private const string Refused = "Choose a regular file in a folder allowed under Settings > AI agents.";

    public static string Folder(string path)
    {
        var folder = Path.TrimEndingDirectorySeparator(LocalPath(path));
        if (!Directory.Exists(folder) || IsLink(folder)) throw new SessionException("Choose a local folder without links.");
        return folder;
    }

    public static FileStream Open(string path, IReadOnlyList<string> folders)
    {
        if (folders.Count == 0) throw new SessionException("First allow a folder under Settings > AI agents.");
        try
        {
            var full = LocalPath(path);
            var root = AllowedFolder(full, folders) ?? throw new SessionException(Refused);
            if (IsLink(root)) throw new SessionException(Refused);
            var current = root;
            foreach (var name in Path.GetRelativePath(root, full).Split(Path.DirectorySeparatorChar))
            {
                current = Path.Combine(current, name);
                if (IsLink(current)) throw new SessionException(Refused);
            }
            var file = new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.Read, 81920, true);
            try
            {
                if (!file.CanSeek || file.Length == 0) throw new SessionException(Refused);
                if (OperatingSystem.IsWindows()) CheckHandle(file, folders);
                return file;
            }
            catch
            {
                file.Dispose();
                throw;
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException)
        {
            throw new SessionException(Refused);
        }
    }

    private static string LocalPath(string path)
    {
        if (!Path.IsPathFullyQualified(path)) throw new SessionException(Refused);
        // No UNC or device names, alternate streams or drive-relative paths.
        if (OperatingSystem.IsWindows() && (!char.IsAsciiLetter(path[0]) || path[1] != ':' || path.AsSpan(2).Contains(':')))
            throw new SessionException(Refused);
        var full = Path.GetFullPath(path);
        if (OperatingSystem.IsWindows() && new DriveInfo(full[..3]).DriveType is not (DriveType.Fixed or DriveType.Removable))
            throw new SessionException(Refused);
        return full;
    }

    private static bool IsLink(string path) => File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint);

    private static string? AllowedFolder(string path, IReadOnlyList<string> folders) =>
        folders.FirstOrDefault(folder => path.StartsWith(Path.EndsInDirectorySeparator(folder) ? folder : folder + Path.DirectorySeparatorChar, StringComparison.Ordinal));

    private static void CheckHandle(FileStream file, IReadOnlyList<string> folders)
    {
        if (!PInvoke.GetFileInformationByHandle(file.SafeFileHandle, out var info) || info.nNumberOfLinks != 1)
            throw new SessionException(Refused);
        var buffer = new char[32768];
        var count = PInvoke.GetFinalPathNameByHandle(file.SafeFileHandle, buffer, 0);
        if (count == 0 || count >= buffer.Length) throw new SessionException(Refused);
        var final = new string(buffer, 0, (int)count);
        if (!final.StartsWith(@"\\?\", StringComparison.Ordinal) || AllowedFolder(final[4..], folders) is null)
            throw new SessionException(Refused);
    }
}
