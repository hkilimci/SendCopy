using System.Security.Cryptography;
using System.Text;
using SendCopy.Session;

namespace SendCopy.Platform;

/// Small secrets in files that only this Windows user can decrypt (DPAPI).
public sealed class DpapiSecrets(string folder) : ISecretStore
{
    public byte[]? Read(string name) =>
        File.Exists(PathOf(name)) ? ProtectedData.Unprotect(File.ReadAllBytes(PathOf(name)), Purpose(name), DataProtectionScope.CurrentUser) : null;

    public void Write(string name, byte[] value)
    {
        Directory.CreateDirectory(folder);
        var path = PathOf(name);
        // Replace the file in one step. A half-written key would make all saved data unreadable.
        using (var stream = File.Create(path + ".tmp"))
        {
            stream.Write(ProtectedData.Protect(value, Purpose(name), DataProtectionScope.CurrentUser));
            stream.Flush(flushToDisk: true);
        }
        File.Move(path + ".tmp", path, overwrite: true);
    }

    public void Remove(string name) => File.Delete(PathOf(name));

    /// Names can hold a relay address, which is no valid file name.
    private string PathOf(string name) => Path.Combine(folder, Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(name)), 0, 16) + ".secret");

    /// Binds the content to its name, so that a renamed file cannot be read.
    private static byte[] Purpose(string name) => Encoding.UTF8.GetBytes("SendCopy:" + name);
}
