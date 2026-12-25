using System.Collections.Immutable;
using System.Text.Json;
using SendCopy.Domain;

namespace SendCopy.Session;

/// Saved devices outside the group. The relay keeps the list, so it is known only while this PC is connected.
public sealed class KnownDevices
{
    private readonly ICore _core;
    private readonly SessionEvents _events;
    /// Changes when the connection ends, so that a late answer is not used.
    private int _connection;

    internal KnownDevices(ICore core, SessionEvents events) => (_core, _events) = (core, events);

    public ImmutableList<KnownDevice> Devices { get; private set; } = [];
    /// Devices of the last one-time codes that are not saved yet.
    public ImmutableList<Contact> Contacts { get; private set; } = [];

    public Task SaveAsync(Contact contact) => ChangeAsync(async () =>
    {
        await _core.CallAsync(new
        {
            op = "add_known_device", device = new { deviceId = contact.DeviceId, deviceName = contact.Name, platform = contact.Platform },
            fingerprint = contact.Fingerprint, action = DeviceRule.Ask.WireName(),
        });
        Contacts = Contacts.RemoveAll(c => c.DeviceId == contact.DeviceId);
    });

    public Task SetRuleAsync(KnownDevice device, DeviceRule rule) =>
        ChangeAsync(() => _core.CallAsync(new { op = "update_known_device", knownDeviceId = device.Id, action = rule.WireName() }));

    /// An empty tag removes it.
    public Task SetTagAsync(KnownDevice device, string tag) =>
        ChangeAsync(() => _core.CallAsync(new { op = "update_known_device", knownDeviceId = device.Id, tag = tag.Trim() }));

    public Task ForgetAsync(KnownDevice device) => ChangeAsync(async () =>
    {
        await _core.CallAsync(new { op = "delete_known_device", knownDeviceId = device.Id });
        Devices = Devices.RemoveAll(d => d.Id == device.Id);
    });

    internal async Task RefreshAsync()
    {
        var connection = _connection;
        try
        {
            var devices = await _core.CallAsync(new { op = "known_devices" });
            if (connection != _connection) return;
            Devices = [.. devices.EnumerateArray().Select(ParseDevice)];
            _events.Change();
            var contacts = await _core.CallAsync(new { op = "contacts" });
            if (connection != _connection) return;
            Contacts = [.. contacts.EnumerateArray().Select(ParseContact)];
            _events.Change();
        }
        // The next connection or event reads the lists again.
        catch (CoreFailure) { }
    }

    internal void Offline()
    {
        _connection++;
        (Devices, Contacts) = ([], []);
    }

    /// Reads the lists again also after a failure, because the relay may have changed them.
    private async Task ChangeAsync(Func<Task> action)
    {
        try { await action(); }
        finally
        {
            _events.Change();
            _events.Watch(RefreshAsync());
        }
    }

    private static KnownDevice ParseDevice(JsonElement device) => new(
        device.GetProperty("knownDeviceId").GetString()!, device.Text("knownDeviceName") ?? "Device", device.Text("knownDevicePlatform") ?? "",
        device.TryGetProperty("isConnected", out var online) && online.ValueKind == JsonValueKind.True,
        DeviceRules.Parse(device.Text("action") ?? ""), device.Text("remoteAction") is { } remote ? DeviceRules.Parse(remote) : null, device.Text("tag") ?? "");

    private static Contact ParseContact(JsonElement contact) => new(
        contact.GetProperty("deviceId").GetString()!, contact.Text("deviceName") ?? "Device", contact.Text("platform") ?? "",
        contact.Text("fingerprint") ?? "", contact.Text("metAt") ?? "");
}
