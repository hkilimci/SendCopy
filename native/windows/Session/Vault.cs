using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using SendCopy.Core;

namespace SendCopy.Session;

/// Small secrets under the protection of the operating system.
public interface ISecretStore
{
    byte[]? Read(string name);
    void Write(string name, byte[] value);
    void Remove(string name);
}

/// The stable identity of this device. The relay binds the ID to the key of the seed.
public sealed record DeviceIdentity(string Id, byte[] Seed)
{
    private const string Name = "identity";

    public static DeviceIdentity LoadOrCreate(ISecretStore secrets, Func<byte[]>? generateSeed = null)
    {
        if (secrets.Read(Name) is { } saved)
        {
            var identity = JsonSerializer.Deserialize<DeviceIdentity>(saved);
            if (identity is not { Seed.Length: 32 } || !Guid.TryParse(identity.Id, out _)) throw new InvalidDataException("The saved identity is not valid.");
            return identity;
        }
        var created = new DeviceIdentity(Guid.NewGuid().ToString(), (generateSeed ?? SendCopyCore.GenerateSeed)());
        secrets.Write(Name, JsonSerializer.SerializeToUtf8Bytes(created));
        return created;
    }
}

/// Encrypted files in one folder. A file that was changed or renamed cannot be read.
public sealed class Vault
{
    private const string KeyName = "vault-key";
    private const string Extension = ".enc";
    private static readonly int NonceSize = AesGcm.NonceByteSizes.MaxSize, TagSize = AesGcm.TagByteSizes.MaxSize;
    private static readonly JsonSerializerOptions Json = new() { IgnoreReadOnlyProperties = true, Converters = { new JsonStringEnumConverter() } };

    private readonly byte[] _key;
    private readonly string _root;
    private string Staging => Path.Combine(_root, "staging");

    private Vault(string root, byte[] key)
    {
        (_root, _key) = (Path.GetFullPath(root), key);
        Directory.CreateDirectory(_root);
    }

    public static Vault Open(string root, ISecretStore secrets)
    {
        if (secrets.Read(KeyName) is { } saved) return new(root, saved);
        // A new key would make the existing files unreadable for good.
        if (Directory.Exists(root) && Directory.EnumerateFiles(root, "*" + Extension).Any()) throw new InvalidDataException("The key of the saved data is missing. The data was not changed.");
        var key = RandomNumberGenerator.GetBytes(32);
        secrets.Write(KeyName, key);
        return new(root, key);
    }

    public void Save(string name, byte[] content)
    {
        var file = new byte[NonceSize + TagSize + content.Length];
        Split(file, out var nonce, out var tag, out var data);
        RandomNumberGenerator.Fill(nonce);
        using (var aes = new AesGcm(_key, TagSize)) aes.Encrypt(nonce, content, data, tag, Encoding.UTF8.GetBytes(name));
        var path = PathOf(name);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        // Replace the file in one step, so that a crash leaves the old or the new content.
        using (var stream = File.Create(path + ".tmp"))
        {
            stream.Write(file);
            stream.Flush(flushToDisk: true);
        }
        File.Move(path + ".tmp", path, overwrite: true);
    }

    /// Null when the file does not exist.
    public byte[]? Load(string name)
    {
        if (!File.Exists(PathOf(name))) return null;
        var file = File.ReadAllBytes(PathOf(name));
        if (file.Length < NonceSize + TagSize) throw new InvalidDataException($"{name} is damaged.");
        Split(file, out var nonce, out var tag, out var data);
        var content = new byte[data.Length];
        using var aes = new AesGcm(_key, TagSize);
        aes.Decrypt(nonce, data, tag, content, Encoding.UTF8.GetBytes(name));
        return content;
    }

    public void SaveJson<T>(string name, T value) => Save(name, JsonSerializer.SerializeToUtf8Bytes(value, Json));
    public T? LoadJson<T>(string name) where T : class => Load(name) is { } content ? JsonSerializer.Deserialize<T>(content, Json) : null;

    public void Remove(string name) => File.Delete(PathOf(name));

    /// Names of the files in a folder of the vault.
    public IEnumerable<string> List(string folder)
    {
        var path = Path.Combine(_root, folder);
        return Directory.Exists(path) ? Directory.GetFiles(path, "*" + Extension).Select(f => $"{folder}/{Path.GetFileNameWithoutExtension(f)}") : [];
    }

    /// Private folder for the unencrypted files of one transfer.
    public string CreateWorkFolder(string transferId) => Directory.CreateDirectory(Path.Combine(Staging, Guid.Parse(transferId).ToString())).FullName;

    /// Deletes the work folder that holds `path`. Files of the user are outside and stay.
    public void RemoveWorkFolder(string path)
    {
        var folder = Path.GetDirectoryName(Path.GetFullPath(path));
        if (folder is not null && Path.GetDirectoryName(folder) == Staging) TryDelete(folder);
    }

    /// Deletes work folders that no path in `used` refers to, for example after a crash.
    public void RemoveUnusedWorkFolders(IEnumerable<string> used)
    {
        if (!Directory.Exists(Staging)) return;
        var keep = used.Select(Path.GetDirectoryName).ToHashSet();
        foreach (var folder in Directory.GetDirectories(Staging)) if (!keep.Contains(folder)) TryDelete(folder);
    }

    /// Another program can hold a file for a moment. The next start deletes what is left.
    internal static void TryDelete(string folder)
    {
        try { if (Directory.Exists(folder)) Directory.Delete(folder, recursive: true); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private string PathOf(string name) => Path.Combine(_root, name + Extension);

    /// File layout: nonce, tag, encrypted content.
    private static void Split(byte[] file, out Span<byte> nonce, out Span<byte> tag, out Span<byte> data)
    {
        nonce = file.AsSpan(0, NonceSize);
        tag = file.AsSpan(NonceSize, TagSize);
        data = file.AsSpan(NonceSize + TagSize);
    }
}
