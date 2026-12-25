using System.Text.Json;

namespace SendCopy.Presentation;

public enum Appearance { System, Light, Dark }

/// Settings of this app on this PC. A `Shortcut` of null is the standard one.
public sealed record AppSettings(
    Shortcut? Shortcut = null, bool CompactPanel = false, bool IsPaused = false, bool WasStarted = false, Appearance Appearance = Appearance.System);

/// Nothing here is secret, so it is a plain file.
public sealed class SettingsFile(string path)
{
    public AppSettings Load()
    {
        try
        {
            var settings = JsonSerializer.Deserialize<AppSettings>(File.ReadAllBytes(path)) ?? new();
            return settings.Shortcut is { IsUsable: false } ? settings with { Shortcut = null } : settings;
        }
        // Without a readable file the app starts with the standard settings.
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { return new(); }
    }

    public void Save(AppSettings settings)
    {
        File.WriteAllBytes(path + ".tmp", JsonSerializer.SerializeToUtf8Bytes(settings));
        File.Move(path + ".tmp", path, overwrite: true);
    }
}
