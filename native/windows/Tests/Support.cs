using System.Collections.Concurrent;
using System.Text;
using System.Text.Json;
using SendCopy.Domain;
using SendCopy.Session;
using Xunit;

/// Runs a test on one thread with a message loop, like the UI thread of the app.
static class UiThread
{
    private sealed class Loop : SynchronizationContext
    {
        public readonly BlockingCollection<Action> Work = [];
        public override void Post(SendOrPostCallback callback, object? state)
        {
            // Late answers after the end of a test have nobody to receive them.
            try { Work.Add(() => callback(state)); }
            catch (InvalidOperationException) { }
        }
    }

    public static Task Run(Func<Task> test)
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        new Thread(() =>
        {
            var loop = new Loop();
            SynchronizationContext.SetSynchronizationContext(loop);
            var running = test();
            running.ContinueWith(_ => loop.Work.CompleteAdding(), TaskScheduler.Default);
            foreach (var work in loop.Work.GetConsumingEnumerable()) work();
            done.SetFromTask(running);
        }) { IsBackground = true }.Start();
        return done.Task;
    }

    /// Waits until the condition holds, and lets the loop run meanwhile.
    public static async Task Until(Func<bool> condition, string what, int seconds = 15)
    {
        for (var end = DateTime.UtcNow.AddSeconds(seconds); !condition(); await Task.Delay(10))
            if (DateTime.UtcNow > end) Assert.Fail($"Did not happen: {what}");
    }
}

sealed class MemorySecrets : ISecretStore
{
    public readonly Dictionary<string, byte[]> Values = [];
    public byte[]? Read(string name) => Values.GetValueOrDefault(name);
    public void Write(string name, byte[] value) => Values[name] = value;
    public void Remove(string name) => Values.Remove(name);
}

sealed class TempFolder : IDisposable
{
    public string Root { get; } = Directory.CreateTempSubdirectory("sendcopy-test-").FullName;
    public string this[string name] => Path.Combine(Root, name);
    public string Write(string name, string text)
    {
        File.WriteAllText(this[name], text);
        return this[name];
    }
    public void Dispose() => Directory.Delete(Root, recursive: true);
}

sealed class Clock : TimeProvider
{
    public DateTimeOffset Now = new(2026, 12, 23, 9, 0, 0, TimeSpan.Zero);
    public override DateTimeOffset GetUtcNow() => Now;
}

/// A core whose answers the test decides. Commands without an answer return null.
sealed class FakeCore : ICore
{
    private readonly ConcurrentQueue<TaskCompletionSource<JsonElement>> _listeners = [];
    private readonly Queue<JsonElement> _events = [];
    public readonly List<JsonElement> Calls = [];
    public readonly Dictionary<string, Func<JsonElement, Task<object?>>> Answers = [];
    public readonly List<string> Cancelled = [];
    public int Connections;
    public List<string> Servers { get; } = [];
    /// Lets the test decide when an attempt to connect ends.
    public Task Connecting = Task.CompletedTask;

    public static CoreFailure Failure(string code, string? reason = null) => new(new(code, "why", reason));
    public void Answer(string op, object? value) => Answers[op] = _ => Task.FromResult(value);
    public void Fail(string op, string code, string? reason = null) => Answers[op] = _ => Task.FromException<object?>(Failure(code, reason));
    public IEnumerable<JsonElement> CallsTo(string op) => Calls.Where(c => c.GetProperty("op").GetString() == op);

    public void Emit(string name, object? data = null)
    {
        var item = JsonSerializer.SerializeToElement(new { name, data = data ?? new { } });
        if (_listeners.TryDequeue(out var listener)) listener.SetResult(item);
        else _events.Enqueue(item);
    }

    public Task ConnectAsync(string server, DeviceIdentity identity, string deviceName)
    {
        Connections++;
        Servers.Add(server);
        return Connecting;
    }

    public async Task<JsonElement> CallAsync(object request, CoreLane lane)
    {
        var json = JsonSerializer.SerializeToElement(request);
        Calls.Add(json);
        var op = json.GetProperty("op").GetString()!;
        await Task.Yield();
        if (op == "next_event")
        {
            if (_events.TryDequeue(out var next)) return next;
            var listener = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
            _listeners.Enqueue(listener);
            return await listener.Task;
        }
        if (op == "disconnect") while (_listeners.TryDequeue(out var listener)) listener.SetException(Failure("disconnected"));
        var fallback = op is "pending_offers" or "join_requests" or "known_devices" or "contacts" ? Array.Empty<object>() : null as object;
        return JsonSerializer.SerializeToElement(Answers.TryGetValue(op, out var answer) ? await answer(json) : fallback);
    }

    public void Cancel(string transferId) => Cancelled.Add(transferId);
    public Dictionary<string, RunProgress> Running { get; set; } = [];
    public IReadOnlyDictionary<string, RunProgress> Progress() => Running;
    public void Dispose() { }
}

static class Make
{
    public static ClipPart Text(string text) => new(ClipFormat.Text, Encoding.UTF8.GetBytes(text));
    public static ClipEntry Clip(string text, string origin = "This PC") => ClipEntry.Content([Text(text)], origin, new(2026, 12, 23, 9, 0, 0, TimeSpan.Zero));
}

/// A thread that handles the messages of Windows and the continuations of `await`, like the UI thread of the app.
static partial class WindowsLoop
{
    private sealed class Context : SynchronizationContext
    {
        public readonly ConcurrentQueue<Action> Work = [];
        public override void Post(SendOrPostCallback callback, object? state) => Work.Enqueue(() => callback(state));
    }

    public static Task Run(Func<Task> test)
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            var context = new Context();
            SynchronizationContext.SetSynchronizationContext(context);
            var running = test();
            while (!running.IsCompleted)
            {
                while (PeekMessage(out var message, 0, 0, 0, 1)) DispatchMessage(message);
                while (context.Work.TryDequeue(out var work)) work();
                Thread.Sleep(1);
            }
            done.SetFromTask(running);
        }) { IsBackground = true };
        // DROP and clipboard functions of Windows expect it.
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        return done.Task;
    }

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    private struct Message { public nint Window; public uint Id; public nint WParam, LParam; public uint Time; public int X, Y, Private; }

    [System.Runtime.InteropServices.DllImport("user32", EntryPoint = "PeekMessageW")]
    private static extern bool PeekMessage(out Message message, nint window, uint first, uint last, uint remove);

    [System.Runtime.InteropServices.DllImport("user32", EntryPoint = "DispatchMessageW")]
    private static extern nint DispatchMessage(in Message message);
}
