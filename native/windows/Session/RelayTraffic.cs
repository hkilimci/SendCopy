using System.Text.Json;
using SendCopy.Domain;

namespace SendCopy.Session;

/// How much file traffic the relay still allows.
public sealed class RelayTraffic
{
    private readonly ICore _core;
    private readonly SessionEvents _events;
    /// Changes when the connection ends, so that a late answer is not used.
    private int _connection;

    internal RelayTraffic(ICore core, SessionEvents events) => (_core, _events) = (core, events);

    /// Null without a connection and on a relay without limits.
    public RelayUsage? Usage { get; private set; }

    public void Refresh() => _events.Watch(RefreshAsync());

    private async Task RefreshAsync()
    {
        var connection = _connection;
        try
        {
            var answer = await _core.CallAsync(new { op = "relay_usage" });
            if (connection != _connection) return;
            Usage = Parse(answer);
            _events.Change();
        }
        // Only for information. The next look asks again.
        catch (CoreFailure) { }
    }

    /// The relay sends it once, when the group has used most of its limit.
    internal void Warn(JsonElement data)
    {
        if (Parse(data) is not { } usage) return;
        Usage = usage;
        _events.Change();
        _events.Notify("Your group has used most of its relay traffic for this month. Files between devices on the same network do not count.");
    }

    internal void Offline()
    {
        _connection++;
        Usage = null;
    }

    private static RelayUsage? Parse(JsonElement data)
    {
        if (data.Number("groupLimit") is not { } limit || data.Number("groupBytes") is not { } used || data.Number("resetsAt") is not { } resets) return null;
        return new((long)used, (long)limit, DateTimeOffset.FromUnixTimeMilliseconds((long)resets));
    }
}
