using System.Text.Json;
using SendCopy.Platform;
using SendCopy.Session;
using Xunit;

public class AgentTests
{
    [Theory]
    [InlineData("[]")]
    [InlineData("null")]
    [InlineData("""{"mcpServers":{},"mcpServers":{}}""")]
    [InlineData("""{"mcpServers":{"sendcopy":{"command":"a","command":"b"}}}""")]
    public void Invalid_Claude_settings_do_not_break_the_settings_page_or_get_overwritten(string json)
    {
        using var temp = new TempFolder();
        var file = temp.Write("claude.json", json);
        var claude = new ClaudeDesktop(file, temp["sendcopy-mcp.exe"]);
        Assert.False(claude.IsConnected);
        Assert.True(Record.Exception(() => claude.SetConnected(true)) is InvalidDataException or JsonException or ArgumentException);
        Assert.Equal(json, File.ReadAllText(file));
    }

    [Fact]
    public void An_agent_can_only_open_a_regular_file_inside_a_selected_folder()
    {
        using var temp = new TempFolder();
        var folder = Directory.CreateDirectory(temp["allowed"]).FullName;
        var sibling = Directory.CreateDirectory(temp["allowed-other"]).FullName;
        var secret = temp.Write(Path.Combine(sibling, "other.txt"), "private");
        var file = temp.Write(Path.Combine(folder, "file.txt"), "hello");
        var allowed = AgentFiles.Folder(folder);
        using (var opened = AgentFiles.Open(file, [allowed])) Assert.Equal(5, opened.Length);
        Assert.Throws<SessionException>(() => AgentFiles.Open(file, []));
        foreach (var path in new[] { "file.txt", secret, folder, Path.Combine(folder, "..", "allowed-other", "other.txt") })
            Assert.Throws<SessionException>(() => AgentFiles.Open(path, [allowed]));
        if (OperatingSystem.IsWindows())
        {
            foreach (var path in new[] { file + ":Zone.Identifier", @"\\server\share\doc", @"\\?\C:\doc", @"\\.\pipe\name" })
                Assert.Throws<SessionException>(() => AgentFiles.Open(path, [allowed]));
        }
        else
        {
            var link = Directory.CreateSymbolicLink(Path.Combine(folder, "link"), sibling);
            Assert.Throws<SessionException>(() => AgentFiles.Open(Path.Combine(link.FullName, "other.txt"), [allowed]));
        }
    }

    [Fact]
    public void Claude_preserves_existing_settings_and_refuses_a_conflicting_or_invalid_file()
    {
        using var temp = new TempFolder();
        var file = temp.Write("claude.json", """{"mcpServers":{"other":{"command":"keep"}},"theme":"dark"}""");
        var claude = new ClaudeDesktop(file, temp["sendcopy-mcp.exe"]);
        Assert.False(claude.IsConnected);
        claude.SetConnected(true);
        Assert.True(claude.IsConnected);
        var other = new ClaudeDesktop(file, temp["different.exe"]);
        Assert.Throws<InvalidDataException>(() => other.SetConnected(true));
        claude.SetConnected(false);
        var settings = JsonSerializer.Deserialize<JsonElement>(File.ReadAllText(file));
        Assert.False(settings.GetProperty("mcpServers").TryGetProperty("sendcopy", out _));
        Assert.Equal("keep", settings.GetProperty("mcpServers").GetProperty("other").GetProperty("command").GetString());
        Assert.Equal("dark", settings.GetProperty("theme").GetString());
        File.WriteAllText(file, "{");
        Assert.ThrowsAny<JsonException>(() => claude.SetConnected(true));
        Assert.Equal("{", File.ReadAllText(file));
    }
}
