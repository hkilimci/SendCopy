using System.Collections.Concurrent;
using System.Text.Json;
using SendCopy.Core;
using SendCopy.Domain;

namespace SendCopy.Session;

/// `Command` keeps short commands in order, and each can wait for the relay for a moment. `Local` is for those that never
/// do. `Events` waits for events, and `Own` gives a transfer or a text its own thread, because both can take long.
public enum CoreLane { Command, Local, Events, Own }

/// `StateFolder` belongs to the core alone. With `Reset` this device starts again as a new one.
public sealed record CoreConnection(string Server, string StateFolder, string DeviceName, bool Reset = false);

/// The Rust core. Its commands are in docs/native-apps.md.
public interface ICore : IDisposable
{
    Task ConnectAsync(CoreConnection connection, byte[] seed);
    /// `request` is serialized to JSON and has the command name in `op`. Throws `CoreFailure`.
    Task<JsonElement> CallAsync(object request, CoreLane lane = CoreLane.Command);
    /// Asks a running transfer to stop. Its own command then reports the outcome. False when the core does not run it.
    bool Cancel(string transferId);
    IReadOnlyDictionary<string, RunProgress> Progress();
}

/// How far a running transfer is. `Share` is the finished part, from 0 to 1. `WaitingFor` is a sentence for the user while the
/// relay does not carry the file and the devices do not reach each other.
public sealed record RunProgress(double Share, string? WaitingFor = null);

public sealed class CoreFailure(CoreError error) : Exception(error.Message)
{
    public CoreError Error => error;
}

/// A problem that the user can understand and solve.
public sealed class SessionException(string message) : Exception(message);

public sealed class CoreClient : ICore
{
    /// Rust runs transfers on the calling thread, and debug builds need more than the default stack.
    private const int StackSize = 8 * 1024 * 1024;

    private readonly SendCopyCore _core = new();
    private readonly Worker _commands = new("sendcopy.command"), _local = new("sendcopy.local"), _events = new("sendcopy.events");

    public Task ConnectAsync(CoreConnection connection, byte[] seed) => Run(CoreLane.Command, () => Decode(_core.Connect(JsonSerializer.Serialize(new
    {
        server = connection.Server, stateDirectory = connection.StateFolder, deviceName = connection.DeviceName, platform = "windows", reset = connection.Reset,
    }), seed)));

    public Task<JsonElement> CallAsync(object request, CoreLane lane = CoreLane.Command)
    {
        var json = JsonSerializer.Serialize(request);
        return Run(lane, () => Decode(_core.Call(json)));
    }

    public bool Cancel(string transferId) => _core.Cancel(transferId);

    public IReadOnlyDictionary<string, RunProgress> Progress()
    {
        var running = new Dictionary<string, RunProgress>();
        foreach (var transfer in Decode(_core.Progress()).EnumerateObject())
        {
            var total = transfer.Value.Number("totalBytes") ?? 0;
            var waitingFor = transfer.Value.Text("waitingFor");
            if (total <= 0 && waitingFor is null) continue;
            running[transfer.Name] = new(total > 0 ? Math.Min(1, (transfer.Value.Number("bytesProcessed") ?? 0) / total) : 0, waitingFor);
        }
        return running;
    }

    /// Commands that still wait return `disconnected`.
    public void Dispose()
    {
        _core.Dispose();
        _commands.Dispose();
        _local.Dispose();
        _events.Dispose();
    }

    private Task<JsonElement> Run(CoreLane lane, Func<JsonElement> call)
    {
        var done = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
        void Job()
        {
            try { done.SetResult(call()); }
            catch (Exception error) { done.SetException(error); }
        }
        switch (lane)
        {
            case CoreLane.Command: _commands.Add(Job); break;
            case CoreLane.Local: _local.Add(Job); break;
            case CoreLane.Events: _events.Add(Job); break;
            default: Start("sendcopy.own", Job); break;
        }
        return done.Task;
    }

    private static JsonElement Decode(string response)
    {
        var envelope = JsonSerializer.Deserialize<JsonElement>(response);
        if (envelope.GetProperty("ok").GetBoolean()) return envelope.GetProperty("value");
        var error = envelope.GetProperty("error");
        throw new CoreFailure(new(error.Text("code") ?? "unknown", error.Text("message") ?? "The core failed.", error.Text("reason")));
    }

    private static void Start(string name, Action body) => new Thread(() => body(), StackSize) { IsBackground = true, Name = name }.Start();

    /// Runs jobs one after another on its own thread.
    private sealed class Worker : IDisposable
    {
        private readonly BlockingCollection<Action> _jobs = [];

        public Worker(string name) => Start(name, () => { foreach (var job in _jobs.GetConsumingEnumerable()) job(); });

        public void Add(Action job) => _jobs.Add(job);
        public void Dispose() => _jobs.CompleteAdding();
    }
}

internal static class JsonExtensions
{
    /// Null when the field is missing or not a string.
    public static string? Text(this JsonElement value, string field) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(field, out var found) && found.ValueKind == JsonValueKind.String ? found.GetString() : null;

    /// False when the field is missing.
    public static bool Flag(this JsonElement value, string field) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(field, out var found) && found.ValueKind == JsonValueKind.True;

    /// The items of a list, which can be missing.
    public static IEnumerable<JsonElement> List(this JsonElement value, string field) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(field, out var found) && found.ValueKind == JsonValueKind.Array ? found.EnumerateArray() : [];

    public static double? Number(this JsonElement value, string field) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(field, out var found) && found.ValueKind == JsonValueKind.Number ? found.GetDouble() : null;
}
