using System.Collections.Immutable;
using System.Text.Json;
using SendCopy.Domain;

namespace SendCopy.Session;

/// Saved devices outside the group. The core keeps the list, so it is known only while this PC is connected.
public sealed class KnownDevices
{
    private readonly ICore _core;
    private readonly Reading _devices;

    internal KnownDevices(ICore core, Reading devices) => (_core, _devices) = (core, devices);

    public ImmutableList<KnownDevice> Devices { get; private set; } = [];
    /// Devices of the last one-time codes that are not saved yet.
    public ImmutableList<Contact> Contacts { get; private set; } = [];

    public Task SaveAsync(Contact contact) => ChangeAsync(new { op = "save_device", deviceId = contact.Id, rule = DeviceRule.Ask.WireName() });

    public Task SetRuleAsync(KnownDevice device, DeviceRule rule) => ChangeAsync(new { op = "update_device", deviceId = device.Id, rule = rule.WireName() });

    /// An empty tag removes it.
    public Task SetTagAsync(KnownDevice device, string tag) => ChangeAsync(new { op = "update_device", deviceId = device.Id, tag = tag.Trim() });

    public Task ForgetAsync(KnownDevice device) => ChangeAsync(new { op = "forget_device", deviceId = device.Id });

    /// Takes the answer of `devices`.
    internal void Show(JsonElement devices) =>
        (Devices, Contacts) = ([.. devices.List("saved").Select(ParseDevice)], [.. devices.List("contacts").Select(ParseContact)]);

    /// Without a connection nothing can be sent.
    internal void Offline() => Devices = [.. Devices.Select(d => d with { IsOnline = false })];

    internal void Clear() => (Devices, Contacts) = ([], []);

    /// Reads the lists again also after a failure, because the core changes them before it tells the relay.
    private async Task ChangeAsync(object command)
    {
        try { await _core.CallAsync(command); }
        finally { await _devices.RunAsync(); }
    }

    private static KnownDevice ParseDevice(JsonElement device) => new(
        device.GetProperty("deviceId").GetString()!, device.Text("deviceName") ?? "Device", device.Text("platform") ?? "",
        device.Flag("isConnected"), DeviceRules.Parse(device.Text("rule") ?? ""), device.Text("tag") ?? "");

    private static Contact ParseContact(JsonElement contact) => new(
        contact.GetProperty("deviceId").GetString()!, contact.Text("deviceName") ?? "Device", contact.Text("platform") ?? "");
}
