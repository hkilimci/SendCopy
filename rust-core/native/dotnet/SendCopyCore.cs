using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

namespace SendCopy.Core;

/// Thin P/Invoke bridge. Connect and Call block: use threads with a large stack
/// instead of the UI thread or the thread pool. Store the seed in OS secure storage.
public sealed class SendCopyCore : IDisposable
{
    private const string Library = "sendcopy_core";
    private long _handle;
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern uint sc_abi_version();
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern ulong sc_engine_create();
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sc_seed_generate([Out] byte[] output, nuint length);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern IntPtr sc_engine_connect(ulong handle, byte[] config, nuint configLength, byte[] seed, nuint seedLength);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern IntPtr sc_engine_call(ulong handle, byte[] request, nuint length);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern IntPtr sc_engine_progress(ulong handle);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sc_engine_cancel(ulong handle, byte[] transferId, nuint length);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sc_engine_close(ulong handle);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern void sc_string_free(IntPtr pointer);

    public SendCopyCore()
    {
        if (sc_abi_version() != 3) throw new InvalidOperationException("Unsupported SendCopy ABI");
        _handle = unchecked((long)sc_engine_create());
        if (_handle == 0) throw new InvalidOperationException("Cannot create SendCopy engine");
    }

    public static byte[] GenerateSeed()
    {
        var result = new byte[32];
        if (sc_seed_generate(result, (nuint)result.Length) == 1) return result;
        CryptographicOperations.ZeroMemory(result);
        throw new InvalidOperationException("Cannot generate identity seed");
    }

    private ulong Handle
    {
        get
        {
            long value = Interlocked.Read(ref _handle);
            return value == 0 ? throw new ObjectDisposedException(nameof(SendCopyCore)) : unchecked((ulong)value);
        }
    }

    private static string Consume(IntPtr pointer)
    {
        if (pointer == IntPtr.Zero) throw new InvalidOperationException("Empty native response");
        try { return Marshal.PtrToStringUTF8(pointer) ?? throw new InvalidOperationException("Invalid native UTF-8"); }
        finally { sc_string_free(pointer); }
    }

    public string Connect(string configurationJson, byte[] seed)
    {
        if (seed.Length != 32) throw new ArgumentException("Expected 32 seed bytes", nameof(seed));
        var config = Encoding.UTF8.GetBytes(configurationJson);
        return Consume(sc_engine_connect(Handle, config, (nuint)config.Length, seed, (nuint)seed.Length));
    }

    public string Call(string requestJson)
    {
        var request = Encoding.UTF8.GetBytes(requestJson);
        return Consume(sc_engine_call(Handle, request, (nuint)request.Length));
    }

    /// Requests cancellation of one running transfer from any thread.
    public bool Cancel(string transferId)
    {
        var id = Encoding.UTF8.GetBytes(transferId);
        return sc_engine_cancel(Handle, id, (nuint)id.Length) == 1;
    }

    public string Progress() => Consume(sc_engine_progress(Handle));

    public void Dispose()
    {
        long handle = Interlocked.Exchange(ref _handle, 0);
        if (handle != 0) _ = sc_engine_close(unchecked((ulong)handle));
        GC.SuppressFinalize(this);
    }
}
