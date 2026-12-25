using System.Collections.ObjectModel;
using SendCopy.Domain;
using SendCopy.Session;

namespace SendCopy.Presentation;

/// A saved device outside the group.
public sealed class KnownRow : Observable
{
    private KnownDevice _device;
    private string _tagInput;
    private bool _isOpen;

    internal KnownRow(KnownDevice device) => (_device, _tagInput) = (device, device.Tag);

    public KnownDevice Device => _device;
    public string Name => _device.Name;
    public string Tag => _device.Tag;
    public bool HasTag => Tag.Length > 0;
    public bool IsOnline => _device.IsOnline;
    public bool CanReceive => _device is { IsReachable: true, IsOnline: true };
    public bool IsReachable => _device.IsReachable;
    public bool NeedsCode => !_device.IsReachable;
    public string Detail => Texts.Platform(_device.Platform) + _device switch
    {
        { RemoteRule: null } => " · has not saved this PC, needs a one-time code",
        { RemoteRule: DeviceRule.OneTimeCode } => " · receives only with a one-time code",
        { IsOnline: false } => " · offline",
        { RemoteRule: DeviceRule.Ask } => " · asks before it receives",
        _ => "",
    };

    /// Place of the rule in the list of all rules.
    public int RuleIndex => (int)_device.Rule;
    /// The settings of this device are visible.
    public bool IsOpen { get => _isOpen; set => Set(ref _isOpen, value); }
    /// The group has another device that can get these settings.
    public string TagInput
    {
        get => _tagInput;
        set { if (Set(ref _tagInput, value)) Raise(nameof(CanSaveTag)); }
    }
    public bool CanSaveTag => TagInput.Trim() != Tag;

    internal void Update(KnownDevice device)
    {
        var isTyping = CanSaveTag;
        if (!Set(ref _device, device, nameof(Device))) return;
        if (!isTyping) TagInput = device.Tag;
        foreach (var name in new[]
        {
            nameof(Name), nameof(Tag), nameof(HasTag), nameof(IsOnline), nameof(CanReceive), nameof(IsReachable), nameof(NeedsCode), nameof(Detail),
            nameof(RuleIndex), nameof(CanSaveTag),
        }) Raise(name);
    }

    /// The list shows the choice of the user before the relay has it. This returns to the rule that is valid.
    internal void RestoreRule() => Raise(nameof(RuleIndex));
}

/// A device of the last one-time codes that the user can save.
public sealed class ContactRow(Contact contact)
{
    public Contact Contact => contact;
    public string Title => $"Save {contact.Name}?";
}

/// Known devices: saved devices outside the group, with a rule for what they send and a tag.
public sealed class KnownDevicesModel : Observable
{
    private static readonly string[] StandardTags = ["Family", "Work", "Friends"];

    private readonly RelaySession _session;
    private readonly Activity _activity;
    private (bool, bool) _shown;

    internal KnownDevicesModel(RelaySession session, Activity activity) => (_session, _activity) = (session, activity);

    public ObservableCollection<KnownRow> Rows { get; } = [];
    public ObservableCollection<ContactRow> Contacts { get; } = [];
    /// Tags that the user can choose without typing.
    public IReadOnlyList<string> Tags =>
        [.. _session.Known.Devices.Select(d => d.Tag).Where(tag => tag.Length > 0).Order().Concat(StandardTags).Distinct(StringComparer.CurrentCultureIgnoreCase)];
    public bool HasContacts => Contacts.Count > 0;
    public bool IsEmpty => Rows.Count == 0 && Contacts.Count == 0;

    public Task SaveAsync(ContactRow row) => _activity.RunAsync($"Saving {row.Contact.Name}…", () => _session.Known.SaveAsync(row.Contact));

    /// The suggestion returns with the next one-time code.
    public void Dismiss(ContactRow row) => _activity.Try(() => _session.ChangeSettings(s => s with
    {
        DismissedContacts = [.. (s.DismissedContacts ?? []).Intersect(_session.Known.Contacts.Select(c => c.Id)), row.Contact.Id],
    }));

    public async Task SetRuleAsync(KnownRow row, DeviceRule rule)
    {
        if (row.Device.Rule == rule) return;
        if (!await _activity.RunAsync($"Saving {row.Name}…", () => _session.Known.SetRuleAsync(row.Device, rule))) row.RestoreRule();
    }

    /// Saves the tag that the user typed. An empty one removes it.
    public async Task SaveTagAsync(KnownRow row)
    {
        if (row.CanSaveTag) await _activity.RunAsync($"Saving {row.Name}…", () => _session.Known.SetTagAsync(row.Device, row.TagInput));
    }

    /// Gives the device, with its rule and tag, to the other devices of the group.
    public Task ForgetAsync(KnownRow row) => _activity.RunAsync($"Deleting {row.Name}…", () => _session.Known.ForgetAsync(row.Device));

    internal void Refresh()
    {
        // A device of the group is better reached there.
        var members = _session.Peers.Select(p => p.Id).ToHashSet();
        Rows.Sync([.. _session.Known.Devices.Where(d => !members.Contains(d.Id))], r => r.Device.Id, d => d.Id, d => new(d), (row, device) => row.Update(device));
        Contacts.Sync([.. _session.Known.Contacts.Where(c => _session.Settings.DismissedContacts?.Contains(c.Id) != true)],
            r => r.Contact, c => c, c => new(c), (_, _) => { });
        var now = (HasContacts, IsEmpty);
        if (now == _shown) return;
        _shown = now;
        Raise(nameof(HasContacts));
        Raise(nameof(IsEmpty));
    }
}
