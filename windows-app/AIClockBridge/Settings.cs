using System.Text.Json;

namespace AIClockBridge;

// UserDefaults stand-in: a tiny JSON key/value store under %APPDATA%.
// Holds device_host / device_last_seen, same keys as the Mac app.
static class Settings
{
    static readonly object Lock = new();
    static readonly string Path = System.IO.Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
        "AIClockBridge", "settings.json");
    static Dictionary<string, string> _values;
    static bool _writeFailed;

    static Dictionary<string, string> Values
    {
        get
        {
            if (_values == null)
            {
                try
                {
                    _values = JsonSerializer.Deserialize<Dictionary<string, string>>(
                        File.ReadAllText(Path)) ?? new();
                }
                catch
                {
                    _values = new();
                }
            }
            return _values;
        }
    }

    public static string Get(string key)
    {
        lock (Lock) return Values.TryGetValue(key, out var v) ? v ?? "" : "";
    }

    /// Distinguishes a missing key (use the caller's default) from a key that
    /// was deliberately saved as an empty value (e.g. an empty watchlist).
    public static bool TryGet(string key, out string value)
    {
        lock (Lock) return Values.TryGetValue(key, out value);
    }

    public static void Set(string key, string value)
    {
        lock (Lock)
        {
            // DeviceClient.LastSeenIp is stamped on every device poll; writing
            // settings.json once per second is pure disk churn. A failed write
            // keeps this flag set so the next unchanged poll retries it.
            if (!_writeFailed && Values.TryGetValue(key, out var existing) && existing == value)
                return;
            Values[key] = value;
            try
            {
                Directory.CreateDirectory(System.IO.Path.GetDirectoryName(Path)!);
                var json = JsonSerializer.Serialize(Values,
                    new JsonSerializerOptions { WriteIndented = true });
                // Replace instead of truncating in place so a crash mid-write
                // cannot leave a half-written settings file behind.
                var temp = Path + ".tmp";
                File.WriteAllText(temp, json);
                File.Move(temp, Path, true);
                _writeFailed = false;
            }
            catch
            {
                // best effort; in-memory value still applies for this session
                _writeFailed = true;
                try { File.Delete(Path + ".tmp"); } catch { }
            }
        }
    }
}
