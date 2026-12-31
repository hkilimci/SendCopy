namespace SendCopy.Domain;

/// A code to sign in somewhere, from a message on a phone of the group. It never enters the history.
public sealed record VerificationCode(string Code, string Source, string DeviceName);
