using System.Drawing;
using System.Globalization;
using System.Text;
using System.Text.Json;

namespace AIClockBridge;

// Watchlist quotes from Tencent's free endpoint (no key, realtime for A-shares,
// supports sh/sz/hk/us prefixes in one batch request, GBK-encoded response):
//   https://qt.gtimg.cn/q=sh600519,hk00700,usAAPL
// Each subscribed exchange follows its own session and snapshot schedule.
// The ASCII-only firmware draws the code itself and receives each CJK company
// name as an RGB565 strip from the PC.
sealed class StockMonitor : IDisposable
{
    public record Row(string Symbol, string Code, string Name, string Price, string Pct, int Up);

    const string SymbolsKey = "stock_symbols";
    const string QuoteUrl = "https://qt.gtimg.cn/q=";

    const string CacheKey = "stock_quote_cache_v1";
    static int _generation;
    static event Action WatchlistChanged;

    public static string[] Symbols
    {
        get
        {
            var raw = Settings.TryGet(SymbolsKey, out var stored) ? stored ?? "" : "sh000001";
            return raw.Replace('，', ',') // CN comma happens
                .Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                .Select(Normalize).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        }
        set
        {
            Settings.Set(SymbolsKey, string.Join(",", value));
            Interlocked.Increment(ref _generation);
            WatchlistChanged?.Invoke();
        }
    }

    /// Market prefix must be lowercase but the US ticker must stay UPPERCASE
    /// ("usaapl" gets v_pv_none_match back), so normalize both halves.
    /// HK codes must be zero-padded to 5 digits ("hk1810" -> "hk01810",
    /// otherwise Tencent returns v_pv_none_match).
    static string Normalize(string s)
    {
        var t = s.Trim();
        if (t.Length <= 2) return t.ToLowerInvariant();
        var prefix = t[..2].ToLowerInvariant();
        var body = t[2..].ToUpperInvariant();
        if (prefix == "hk" && body.Length < 5 && body.All(char.IsDigit))
            body = body.PadLeft(5, '0');
        return prefix + body;
    }

    static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(5) };
    static readonly Encoding Gbk;

    static StockMonitor()
    {
        Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
        Encoding enc;
        try { enc = Encoding.GetEncoding("GB18030"); }
        catch { enc = Encoding.Latin1; } // names garble, numbers still parse
        Gbk = enc;
    }

    readonly object _lock = new();
    readonly Dictionary<string, Row> _quotes = new();
    Row[] _rows = Array.Empty<Row>();
    byte[] _jsonCache;
    record SavedQuotes(Row[] Rows, Dictionary<string, DateTimeOffset> Snapshots);
    readonly Dictionary<string, DateTimeOffset> _attempted = new(StringComparer.OrdinalIgnoreCase);
    readonly Dictionary<string, DateTimeOffset> _completed = new(StringComparer.OrdinalIgnoreCase);
    readonly CancellationTokenSource _stop = new();
    readonly SemaphoreSlim _wake = new(0, 1);
    Task _polling;

    // The device's font is ASCII-only, so CJK company names go down as
    // rendered RGB565 strips (same trick as the music title strip): one
    // NameW x NameH strip per row, wire format [1 byte count][strips...].
    // names_rev in /stock tells the device when to re-fetch.
    public const int NameW = 156, NameH = 16;
    int _namesRev;
    byte[] _namesData = { 0 };
    byte[] _namesV2Data = { 0 };
    string _lastNamesKey = null;

    public void Start()
    {
        if (_polling != null) return;
        WatchlistChanged += Wake;
        _polling = Task.Run(() => Poll(_stop.Token));
    }

    void Wake()
    {
        // Multiple quick edits only need one wake-up.
        try { _wake.Release(); } catch (SemaphoreFullException) { }
    }

    public void Dispose()
    {
        WatchlistChanged -= Wake;
        _stop.Cancel();
        try { _polling?.GetAwaiter().GetResult(); } catch (OperationCanceledException) { }
        _wake.Dispose();
        _stop.Dispose();
    }

    public Row[] Snapshot
    {
        get { lock (_lock) return _rows; }
    }

    public byte[] ToJson()
    {
        // The clock polls this every second; reuse the serialized payload
        // until the next quote refresh instead of rebuilding it per request.
        lock (_lock)
        {
            if (_jsonCache != null) return _jsonCache;
            var stocks = _rows.Select(r => new Dictionary<string, object>
            {
                ["code"] = r.Code, ["name"] = r.Name, ["price"] = r.Price,
                ["pct"] = r.Pct, ["up"] = r.Up,
            }).ToArray();
            _jsonCache = JsonSerializer.SerializeToUtf8Bytes(new Dictionary<string, object>
            {
                ["stocks"] = stocks, ["names_rev"] = _namesRev,
            });
            return _jsonCache;
        }
    }

    /// [1 byte count][NameW x NameH RGB565 big-endian per row...]
    public byte[] NamesRgb565
    {
        get { lock (_lock) return _namesData; }
    }

    /// Name-left layout used by firmware 0.4.9 and later.
    public byte[] NamesV2Rgb565
    {
        get { lock (_lock) return _namesV2Data; }
    }

    void Restore()
    {
        if (!Settings.TryGet(CacheKey, out var json)) return;
        try
        {
            var saved = JsonSerializer.Deserialize<SavedQuotes>(json);
            if (saved?.Rows == null || saved.Snapshots == null) return;
            foreach (var row in saved.Rows)
                if (row?.Symbol != null) _quotes[row.Symbol] = row;
            foreach (var (symbol, stamp) in saved.Snapshots)
            {
                if (!_quotes.ContainsKey(symbol.ToLowerInvariant())) continue;
                _attempted[symbol] = stamp;
                _completed[symbol] = stamp;
            }
        }
        catch (JsonException) { } // A damaged cache can be rebuilt from quotes.
    }

    void Save()
    {
        Settings.Set(CacheKey, JsonSerializer.Serialize(new SavedQuotes(_rows, _completed)));
    }

    async Task Poll(CancellationToken token)
    {
        Restore();
        string[] previous = null;
        while (!token.IsCancellationRequested)
        {
            var generation = Volatile.Read(ref _generation);
            var symbols = Symbols;
            if (previous == null || !symbols.SequenceEqual(previous))
            {
                var retained = new HashSet<string>(symbols, StringComparer.OrdinalIgnoreCase);
                foreach (var key in _attempted.Keys.Where(k => !retained.Contains(k)).ToArray())
                {
                    _attempted.Remove(key);
                    _completed.Remove(key);
                }
                Publish(Array.Empty<Row>(), symbols);
                if (previous != null) Save();
                previous = symbols;
            }
            var plan = StockMarketSchedule.Plan(symbols, _attempted, DateTimeOffset.UtcNow);
            if (plan.Symbols.Length > 0)
            {
                var rows = Array.Empty<Row>();
                try
                {
                    var bytes = await Http.GetByteArrayAsync(QuoteUrl + string.Join(",", plan.Symbols.Select(Uri.EscapeDataString)), token);
                    rows = Parse(Gbk.GetString(bytes), plan.Symbols);
                }
                catch (HttpRequestException) { }
                catch (OperationCanceledException) when (!token.IsCancellationRequested) { }
                token.ThrowIfCancellationRequested();
                if (generation != Volatile.Read(ref _generation)) continue;
                if (rows.Length > 0) Publish(rows, symbols);
                foreach (var (symbol, stamp) in plan.Events) _attempted[symbol] = stamp;
                if (plan.Events.Count > 0)
                {
                    foreach (var row in rows)
                        if (plan.Events.TryGetValue(row.Symbol, out var stamp)) _completed[row.Symbol] = stamp;
                    Save();
                }
            }
            var delay = plan.Next - DateTimeOffset.UtcNow;
            if (delay > TimeSpan.Zero) await _wake.WaitAsync(delay, token);
        }
    }

    /// Keep the last good quote for every watched symbol. An empty or partial
    /// Tencent reply must not blank the display, and a symbol removed from the
    /// watchlist must disappear from the next response.
    internal static Row[] MergeRows(Dictionary<string, Row> cache, Row[] parsed, string[] symbols)
    {
        var retained = new HashSet<string>(symbols.Select(s => s.ToLowerInvariant()));
        foreach (var row in parsed)
            if (retained.Contains(row.Symbol)) cache[row.Symbol] = row;
        foreach (var stale in cache.Keys.Where(k => !retained.Contains(k)).ToArray())
            cache.Remove(stale);
        return symbols.Select(s => s.ToLowerInvariant())
            .Where(cache.ContainsKey).Select(k => cache[k]).ToArray();
    }

    void Publish(Row[] parsed, string[] symbols)
    {
        Row[] rows;
        lock (_lock)
        {
            rows = MergeRows(_quotes, parsed, symbols);
        }
        // Firmware can show five rows; render every name strip the device may
        // draw so the last row is not left blank.
        var top = rows.Take(5).ToArray();
        var key = top.Length + "|" + string.Join("\n", top.Select(r => r.Name));
        lock (_lock)
        {
            if (key == _lastNamesKey)
            {
                if (_rows.SequenceEqual(rows)) return;
                _rows = rows;
                _jsonCache = null;
                return;
            }
        }
        var (v1, v2) = RenderNameStrips(top);
        lock (_lock)
        {
            if (key != _lastNamesKey)
            {
                _lastNamesKey = key;
                _namesData = v1;
                _namesV2Data = v2;
                _namesRev++;
            }
            // Rows, their name strips and names_rev become visible together.
            _rows = rows;
            _jsonCache = null;
        }
    }

    static (byte[] V1, byte[] V2) RenderNameStrips(Row[] top)
    {
        const int frameBytes = NameW * NameH * 2;
        var v1 = new byte[1 + top.Length * frameBytes];
        var v2 = new byte[1 + top.Length * frameBytes];
        v1[0] = (byte)top.Length;
        v2[0] = (byte)top.Length;
        for (int i = 0; i < top.Length; i++)
        {
            var right = RenderNameStrip(top[i].Name, StringAlignment.Far, 9f);
            var left = RenderNameStrip(top[i].Name, StringAlignment.Near, 10f);
            if (right.Length != frameBytes) right = new byte[frameBytes];
            if (left.Length != frameBytes) left = new byte[frameBytes];
            Buffer.BlockCopy(right, 0, v1, 1 + i * frameBytes, frameBytes);
            Buffer.BlockCopy(left, 0, v2, 1 + i * frameBytes, frameBytes);
        }
        return (v1, v2);
    }

    static byte[] RenderNameStrip(string name, StringAlignment alignment, float fontSize)
    {
        try
        {
            using var bmp = new Bitmap(NameW, NameH);
            using var g = Graphics.FromImage(bmp);
            g.Clear(Color.Black);
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
            using var font = new Font("Microsoft YaHei UI", fontSize);
            using var brush = new SolidBrush(Color.FromArgb(184, 184, 184));
            using var format = new StringFormat
            {
                Alignment = alignment,
                Trimming = StringTrimming.EllipsisCharacter,
                FormatFlags = StringFormatFlags.NoWrap,
            };
            g.DrawString(name, font, brush, new RectangleF(0, 0, NameW, NameH), format);
            return Rgb565.Encode(bmp);
        }
        catch
        {
            // A missing font or GDI+ failure must not stop quotes publishing.
            return new byte[NameW * NameH * 2];
        }
    }

    /// Response is lines of `v_sh600519="1~贵州茅台~600519~1212.00~...";`
    /// fields split by "~": [1]=name [3]=price [31]=change [32]=change%.
    internal static Row[] Parse(string text, string[] order)
    {
        var bySymbol = new Dictionary<string, Row>();
        foreach (var line in text.Split('\n', StringSplitOptions.RemoveEmptyEntries))
        {
            var eq = line.IndexOf('=');
            if (eq < 0 || !line.StartsWith("v_", StringComparison.Ordinal)) continue;
            var symbol = line[2..eq].ToLowerInvariant();
            var f = line[(eq + 1)..].Trim('"', ';', '\r').Split('~');
            if (f.Length <= 32 ||
                !TryNumber(f[3], out _) ||
                !TryNumber(f[31], out var chg) ||
                !TryNumber(f[32], out var pct)) continue;
            // lowercase key so the case-normalized query symbol still matches
            bySymbol[symbol] = new Row(
                symbol, DisplayCode(symbol), f[1], f[3].Trim(),
                FormatPct(pct), chg > 0 ? 1 : (chg < 0 ? -1 : 0));
        }
        return order.Select(s => s.ToLowerInvariant())
            .Where(bySymbol.ContainsKey).Select(s => bySymbol[s]).ToArray();
    }

    static bool TryNumber(string text, out double value) =>
        double.TryParse(text, NumberStyles.Float,
            CultureInfo.InvariantCulture, out value) && double.IsFinite(value);

    /// "sh600519" -> "600519", "usAAPL" -> "AAPL", "hk00700" -> "00700"
    static string DisplayCode(string symbol)
    {
        foreach (var p in new[] { "sh", "sz", "bj", "hk", "us" })
        {
            if (symbol.StartsWith(p) && symbol.Length > 2) return symbol[2..].ToUpperInvariant();
        }
        return symbol.ToUpperInvariant();
    }

    static string FormatPct(double pct) =>
        pct.ToString("+0.00;-0.00;+0.00", CultureInfo.InvariantCulture) + "%";
}
