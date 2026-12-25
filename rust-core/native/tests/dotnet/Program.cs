using SendCopy.Core;
using System.Security.Cryptography;
using System.Text.Json;

using var core = new SendCopyCore();
if (core.Cancel("none")) throw new Exception("No transfer active");
var seed = SendCopyCore.GenerateSeed();
if (seed.Length != 32) throw new Exception("Invalid seed length");
CryptographicOperations.ZeroMemory(seed);
using var progress = JsonDocument.Parse(core.Progress());
if (!progress.RootElement.GetProperty("ok").GetBoolean()) throw new Exception("Invalid progress");
using var result = JsonDocument.Parse(core.Call("{\"op\":\"lan_addresses\"}"));
if (!result.RootElement.GetProperty("ok").GetBoolean()) throw new Exception("Invalid native response");
