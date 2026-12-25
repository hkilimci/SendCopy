using System.Text;
using System.Text.Json;
using SendCopy.Domain;

namespace SendCopy.Session;

/// Exchanges content with a device that is not in the group. Neither device needs a group.
public sealed class OneTimeCodes
{
    /// The other device may enter the code in the last second, and its event can arrive late.
    private static readonly TimeSpan Grace = TimeSpan.FromSeconds(3), CheckPause = TimeSpan.FromSeconds(5);

    private readonly ICore _core;
    private readonly HistoryLibrary _history;
    private readonly TransferManager _transfers;
    private readonly TimeProvider _time;
    private readonly SessionEvents _events;
    private DateTimeOffset _nextCheck;
    private bool _checking, _creating;

    internal OneTimeCodes(ICore core, HistoryLibrary history, TransferManager transfers, TimeProvider time, SessionEvents events) =>
        (_core, _history, _transfers, _time, _events) = (core, history, transfers, time, events);

    /// The code that waits for another device.
    public OneTimeShare? Share { get; private set; }

    /// Creates a code for this entry. A code carries one file or one clipboard item.
    public async Task ShareAsync(ClipEntry entry)
    {
        if (Share is not null || _creating) throw new SessionException("Cancel the current one-time code first.");
        if (entry.Files.Count > 1) throw new SessionException("A one-time code can carry one file.");
        var server = _transfers.RequireServer();
        string? path = null;
        _creating = true;
        try
        {
            path = entry.Files.Count == 1 ? entry.Files[0] : await _transfers.PackAsync(entry);
            var (name, size) = (Path.GetFileName(path), await LocalFiles.CheckSendableAsync(path));
            var created = await _core.CallAsync(new { op = "create_one_time_file", name, fileSize = size });
            // The connection may have ended meanwhile, and the code with it.
            _transfers.RequireServer();
            var expires = _time.GetUtcNow().AddSeconds(created.Number("validitySeconds") ?? 60);
            Set(new(created.Text("code") ?? throw new SessionException("The relay sent no code."), expires, entry.Title, server, path, name));
        }
        catch
        {
            if (path is not null) _transfers.RemoveWorkFolder(path);
            throw;
        }
        finally { _creating = false; }
    }

    /// The relay keeps the code until it expires, but nothing is sent after this.
    public void Cancel()
    {
        if (Share is not { } share) return;
        _transfers.RemoveWorkFolder(share.Path);
        Set(null);
    }

    /// Enters a code from another device. Text arrives at once, and a file arrives as a transfer that needs no further answer.
    public async Task ClaimAsync(string input)
    {
        var code = OneTimeShare.NormalizeCode(input);
        if (code.Length != OneTimeShare.CodeLength) throw new SessionException($"A one-time code has {OneTimeShare.CodeLength} digits.");
        _transfers.RequireServer();
        var claim = await _core.CallAsync(new { op = "claim_one_time_transfer", code });
        var sender = claim.Text("senderDeviceName") ?? "the sender";
        if (claim.Text("text") is { Length: > 0 } text)
        {
            // Until the confirmation the same code returns the text again.
            var entry = ClipEntry.Content([new(ClipFormat.Text, LineEnds.ToWindows(Encoding.UTF8.GetBytes(text)))], sender, _time.GetUtcNow());
            await _history.KeepAsync(entry);
            _events.Receive(entry);
            await _core.CallAsync(new { op = "confirm_one_time_text", code });
        }
        else if (claim.Text("creatorDeviceId") is { } creator)
        {
            _transfers.Consent.CodeEntered(creator, _time.GetUtcNow());
            await _transfers.RefreshOffersAsync();
        }
    }

    internal void Tick()
    {
        if (Share is { } share && _time.GetUtcNow() is var now && now > share.Expires + Grace && now >= _nextCheck) _events.Watch(CheckAsync());
    }

    /// Another device entered the code: the content becomes a normal transfer.
    internal void Claimed(JsonElement claim)
    {
        if (Share is not { } share || claim.Text("code") != share.Code || claim.Text("receiverDeviceId") is not { } receiver) return;
        // First, because the next check tries again when the list cannot be saved.
        _transfers.Enqueue([share.ClaimedBy(receiver, claim.Text("receiverDeviceName") ?? "the other device")]);
        Set(null);
    }

    /// Finds a claim whose event got lost, and ends the code after its time.
    internal async Task CheckAsync()
    {
        if (Share is not { } share || _checking) return;
        _checking = true;
        _nextCheck = _time.GetUtcNow() + CheckPause;
        try
        {
            var state = await _core.CallAsync(new { op = "one_time_status", code = share.Code });
            if (state.Text("receiverDeviceId") is not null) Claimed(state);
            else Expire(share);
        }
        catch (CoreFailure failure) when (failure.Error.Reason == "unavailable") { Expire(share); }
        // The relay did not answer. The next check asks again.
        catch (CoreFailure) { }
        finally { _checking = false; }
    }

    private void Expire(OneTimeShare share)
    {
        if (Share != share || _time.GetUtcNow() <= share.Expires) return;
        Cancel();
        _events.Notify("The one-time code expired.");
    }

    private void Set(OneTimeShare? share)
    {
        Share = share;
        _events.Change();
    }
}
