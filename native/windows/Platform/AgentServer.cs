using System.Collections.Immutable;
using System.IO.Pipes;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using SendCopy.Domain;
using SendCopy.Session;

namespace SendCopy.Platform;

/// One local pipe per question. Like the session, this object lives on the UI thread.
public sealed class AgentServer(RelaySession session, string dataFolder) : IDisposable
{
    private const int Limit = 4 << 20;
    private readonly string _endpoint = Path.Combine(dataFolder, "agents.pipe");
    private CancellationTokenSource? _listening;
    public event Action<string>? Stopped;
    public bool IsEnabled => _listening is not null;
    // The switch reflects the permission that will survive a restart, even if saving it failed.
    public bool IsAllowed => session.Settings.AgentsAllowed;
    public ImmutableList<string> Folders => session.Settings.AgentFolders ?? [];

    public void SetEnabled(bool enabled)
    {
        if (!enabled)
        {
            Stop();
            session.Codes.StopAgentShare();
            if (session.Settings.AgentsAllowed) session.ChangeSettings(s => s with { AgentsAllowed = false });
            return;
        }
        if (IsEnabled) return;
        var id = Guid.NewGuid().ToString("N");
        var pipe = Listen(id, first: true);
        try
        {
            File.WriteAllText(_endpoint + ".tmp", id);
            File.Move(_endpoint + ".tmp", _endpoint, overwrite: true);
            if (!session.Settings.AgentsAllowed) session.ChangeSettings(s => s with { AgentsAllowed = true });
        }
        catch
        {
            pipe.Dispose();
            throw;
        }
        _listening = new();
        _ = AcceptAsync(id, pipe, _listening.Token);
    }

    public void AddFolder(string path)
    {
        var folder = AgentFiles.Folder(path);
        if (!Folders.Contains(folder)) session.ChangeSettings(s => s with { AgentFolders = Folders.Add(folder) });
    }

    public void RemoveFolder(string folder) => session.ChangeSettings(s => s with { AgentFolders = Folders.Remove(folder) });

    private static NamedPipeServerStream Listen(string id, bool first = false)
    {
        using var identity = WindowsIdentity.GetCurrent();
        var security = new PipeSecurity();
        security.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.NetworkSid, null),
            PipeAccessRights.FullControl, System.Security.AccessControl.AccessControlType.Deny));
        security.AddAccessRule(new PipeAccessRule(identity.User!, PipeAccessRights.FullControl, System.Security.AccessControl.AccessControlType.Allow));
        var options = PipeOptions.Asynchronous;
        if (first) options |= PipeOptions.FirstPipeInstance;
        return NamedPipeServerStreamAcl.Create("SendCopy-" + id, PipeDirection.InOut, NamedPipeServerStream.MaxAllowedServerInstances,
            PipeTransmissionMode.Byte, options, 0, 0, security);
    }

    private async Task AcceptAsync(string id, NamedPipeServerStream listener, CancellationToken cancellation)
    {
        try
        {
            while (!cancellation.IsCancellationRequested)
            {
                await listener.WaitForConnectionAsync(cancellation);
                var connected = listener;
                listener = Listen(id);
                _ = ServeAsync(connected, cancellation);
            }
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (cancellation.IsCancellationRequested) return;
            Stop();
            Stopped?.Invoke($"AI agents stopped: {error.Message}");
        }
        finally { listener.Dispose(); }
    }

    private async Task ServeAsync(NamedPipeServerStream pipe, CancellationToken cancellation)
    {
        using (pipe)
        using (var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellation))
        {
            deadline.CancelAfter(TimeSpan.FromSeconds(45));
            var token = deadline.Token;
            try
            {
                object reply;
                try
                {
                    var request = await ReadAsync(pipe, token);
                    reply = new { ok = true, value = await AnswerAsync(request, token) };
                }
                catch (Exception error) when (error is SessionException or CoreFailure) { reply = new { ok = false, message = error.Message }; }
                catch (Exception) { reply = new { ok = false, message = "SendCopy could not process this request." }; }
                await pipe.WriteAsync(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(reply) + "\n"), token);
            }
            catch (Exception error) when (error is IOException or OperationCanceledException) { }
        }
    }

    private static async Task<JsonElement> ReadAsync(Stream pipe, CancellationToken token)
    {
        using var line = new MemoryStream();
        var buffer = new byte[16384];
        while (line.Length < Limit)
        {
            var count = await pipe.ReadAsync(buffer, token);
            if (count == 0 || line.Length + count > Limit) break;
            line.Write(buffer, 0, count);
            if (buffer[count - 1] == '\n') return JsonSerializer.Deserialize<JsonElement>(line.GetBuffer().AsSpan(0, (int)line.Length));
        }
        throw new SessionException("Invalid or oversized request.");
    }

    internal async Task<object> AnswerAsync(JsonElement request, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (!session.Settings.AgentsAllowed) throw new SessionException("AI agents are turned off.");
        string Required(string key) => request.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String &&
            !string.IsNullOrWhiteSpace(value.GetString()) ? value.GetString()! : throw new SessionException($"Missing {key}.");
        var op = Required("op");
        if (op == "transfer") return Status(Required("id"));
        if (session.State != ConnectionState.Online) throw new SessionException("SendCopy is offline.");
        if (session.Group is null) throw new SessionException("This PC is not in a group.");
        switch (op)
        {
            case "devices":
                return session.Peers.Select(p => new { id = p.Id, name = p.Name, platform = p.Platform, online = p.IsOnline }).ToArray();
            case "send_text":
                var device = request.TryGetProperty("device", out var target) && target.ValueKind != JsonValueKind.Null ? Required("device") : null;
                var (sent, problems) = await session.SendGroupTextAsync(Required("text"), device);
                return new { sent, problems };
            case "create_code":
                var entry = ClipEntry.Content([new(ClipFormat.Text, Encoding.UTF8.GetBytes(Required("text")))], "AI agent", DateTimeOffset.UtcNow);
                await session.Codes.ShareAsync(entry, forAgent: true);
                var share = session.Codes.Share ?? throw new SessionException("The code has ended.");
                return new { code = share.Code, seconds = Math.Max(0, (int)(share.Expires - DateTimeOffset.UtcNow).TotalSeconds) };
            case "send_file":
                var path = Required("path");
                var peerId = Required("device");
                var folders = Folders;
                Peer CheckTarget()
                {
                    if (Folders != folders || !session.Settings.AgentsAllowed) throw new SessionException("The allowed folders changed.");
                    if (session.Group is not { IsUsable: true } || session.Peers.Find(p => p.Id == peerId && p.IsOnline) is not { } peer)
                        throw new SessionException("The device is unavailable.");
                    return peer;
                }
                CheckTarget();
                await using (var source = await Task.Run(() => AgentFiles.Open(path, folders), token))
                    return Status(await session.Transfers.SendAgentFileAsync(source, CheckTarget, token));
            default: throw new SessionException("Unknown request.");
        }
    }

    private object Status(string id)
    {
        var transfers = session.Transfers;
        if (transfers.Jobs.Find(j => j.AgentId == id) is { } job)
        {
            var progress = transfers.Progress.GetValueOrDefault(job.Id);
            return new { id, title = job.Title, device = job.PeerName, state = job.Problem is null ? "running" : "stopped",
                percent = (int)((progress?.Share ?? 0) * 100), note = job.Problem ?? progress?.WaitingFor };
        }
        if (transfers.Recent.Find(t => t.AgentId == id) is { } past)
            return new { id, title = past.Title, device = past.PeerName, state = past.Result.ToString().ToLowerInvariant(), note = past.Note };
        throw new SessionException("SendCopy does not know this transfer any more.");
    }

    private void Stop()
    {
        if (_listening is null) return;
        _listening.Cancel();
        _listening.Dispose();
        _listening = null;
        try { File.Delete(_endpoint); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    public void Dispose() => Stop();
}
