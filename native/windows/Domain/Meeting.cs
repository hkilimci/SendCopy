namespace SendCopy.Domain;

public enum MeetingStage { Waiting, ShowNumber, EnterNumber, Confirm, Finishing }

public enum MeetingPurpose { Join, Transfer }

/// Two devices meet once, and then they know each other's key. This says what the user has to do for it. The host is the
/// device that showed a code or belongs to the group. `Number` is only for the guest, who shows it. `Code` is the one-time
/// code that the other device used, only for the host: a late event can be about an earlier code.
public sealed record Meeting(MeetingStage Stage, MeetingPurpose Purpose, bool IsHost, string Number = "", string DeviceName = "", string Code = "")
{
    /// The user typed the right number here, and the other device has to confirm it.
    public bool IsAccepted { get; private init; }

    /// Nothing goes on without the user.
    public bool NeedsUser => Stage is MeetingStage.ShowNumber or MeetingStage.EnterNumber or MeetingStage.Confirm;

    /// A scanned code needs no number, so only the stage before tells whether there was one.
    public Meeting After(Meeting? before) => this with
    {
        IsAccepted = Stage == MeetingStage.Finishing && IsHost && before is { Stage: MeetingStage.EnterNumber } or { IsAccepted: true },
    };
}

/// A device that typed the words of this group. Nothing else is known about it yet.
public sealed record JoinRequest(string Id);

/// What lets another device into the group, while its window is open.
public sealed record GroupCode(string Qr, string Words, DateTimeOffset Expires);

/// Security numbers and one-time codes.
public static class SixDigits
{
    public const int Length = 6;

    /// Keeps digits only, so that "123 456" works.
    public static string Normalize(string input) => string.Concat(input.Where(char.IsAsciiDigit).Take(Length));

    public static string Spaced(string digits) => digits.Length == Length ? $"{digits[..3]} {digits[3..]}" : digits;
}
