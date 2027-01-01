using System.Text.Json;
using System.Text.Json.Nodes;

namespace SendCopy.Platform;

/// Keep other servers and preferences intact when connecting Claude Desktop.
public sealed class ClaudeDesktop(string path, string executable)
{
    public bool IsConnected
    {
        get
        {
            try { return Matches(Read()["mcpServers"]?["sendcopy"]); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException or InvalidDataException or ArgumentException) { return false; }
        }
    }

    private bool Matches(JsonNode? entry) => entry is JsonObject server && server["command"] is JsonValue command &&
        command.TryGetValue<string>(out var value) && string.Equals(value, executable, StringComparison.OrdinalIgnoreCase);

    private JsonObject Read()
    {
        if (!File.Exists(path)) return new();
        using var file = File.OpenRead(path);
        return JsonNode.Parse(file, documentOptions: new JsonDocumentOptions { AllowDuplicateProperties = false }) as JsonObject
            ?? throw new InvalidDataException("Cannot read the Claude Desktop settings.");
    }

    public void SetConnected(bool connect)
    {
        var settings = Read();
        if (!settings.ContainsKey("mcpServers")) settings["mcpServers"] = new JsonObject();
        if (settings["mcpServers"] is not JsonObject servers) throw new InvalidDataException("Cannot read the Claude Desktop servers.");
        if (servers.ContainsKey("sendcopy") && !Matches(servers["sendcopy"]))
            throw new InvalidDataException("Claude Desktop already has another server named sendcopy.");
        if (connect == Matches(servers["sendcopy"])) return;
        if (connect) servers["sendcopy"] = new JsonObject { ["command"] = executable };
        else servers.Remove("sendcopy");
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temporary = path + "." + Guid.NewGuid().ToString("N");
        try
        {
            File.WriteAllText(temporary, settings.ToJsonString(new JsonSerializerOptions { WriteIndented = true }));
            File.Move(temporary, path, overwrite: true);
        }
        finally { File.Delete(temporary); }
    }
}
