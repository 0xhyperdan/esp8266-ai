using System.Globalization;
using System.Text.Json;
using AIClockBridge;

var failures = new List<string>();

void Assert(bool condition, string name)
{
    if (!condition) failures.Add(name);
}

var status = new StatusService().Snapshot(musicPlaying: true);
using var statusDocument = JsonDocument.Parse(status);
var statusRoot = statusDocument.RootElement;
Assert(statusRoot.EnumerateObject().Select(property => property.Name).OrderBy(name => name)
    .SequenceEqual(new[] { "music_playing", "ts" }), "status envelope contains only heartbeat fields");
Assert(statusRoot.GetProperty("music_playing").GetBoolean(), "status envelope carries music flag");

foreach (var mode in new[] { "auto", "claude", "codex", "home", "usage", "info", "net", "pomodoro", "unknown" })
{
    Assert(DeviceClient.NormalizeMode(mode) == "weather", $"legacy mode migrates to weather: {mode}");
}
Assert(DeviceClient.NormalizeMode("salary") == "salary", "salary mode is retained");
Assert(DeviceClient.NormalizeMode("printer") == "printer", "native printer status identity is retained without adding unsupported menu controls");

Assert(DeviceClient.IsClockInfo(JsonSerializer.SerializeToElement(new
{
    mode = "weather",
    fw = "1.0.0",
})), "clock discovery accepts minimal status fields");
Assert(!DeviceClient.IsClockInfo(JsonSerializer.SerializeToElement(new
{
    mode = "weather",
})), "clock discovery rejects an incomplete response");

// Quote parsing and formatting must not follow the Windows regional format.
var originalCulture = CultureInfo.CurrentCulture;
try
{
    CultureInfo.CurrentCulture = new CultureInfo("de-DE");
    var fields = new string[40];
    fields[1] = "贵州茅台";
    fields[3] = "1212.50";
    fields[31] = "12.50";
    fields[32] = "1.04";
    var payload = "v_sh600519=\"" + string.Join("~", fields) + "\";\n";
    var quote = StockMonitor.Parse(payload, new[] { "sh600519" }).Single();
    Assert(quote.Symbol == "sh600519", "stock parse keeps the full Tencent symbol");
    Assert(quote.Code == "600519", "stock parse derives the display code");
    Assert(quote.Price == "1212.50", "stock price uses invariant decimal formatting");
    Assert(quote.Pct == "+1.04%", "stock change percent uses invariant decimal formatting");
}
finally
{
    CultureInfo.CurrentCulture = originalCulture;
}

// Empty or partial replies keep the last good quote; removed symbols disappear.
var cache = new Dictionary<string, StockMonitor.Row>();
var maotai = new StockMonitor.Row("sh600519", "600519", "贵州茅台", "1200.00", "+1.00%", 1);
var pingan = new StockMonitor.Row("sz000001", "000001", "平安银行", "10.00", "-1.00%", -1);
cache[maotai.Symbol] = maotai;
cache[pingan.Symbol] = pingan;
var merged = StockMonitor.MergeRows(cache,
    new[] { new StockMonitor.Row("sz000001", "000001", "平安银行", "10.10", "+1.00%", 1) },
    new[] { "sh600519", "sz000001" });
Assert(merged.Length == 2 && merged[0].Price == "1200.00" && merged[1].Price == "10.10",
    "partial quote response keeps the previous good row and applies the new one");
var kept = StockMonitor.MergeRows(cache, Array.Empty<StockMonitor.Row>(),
    new[] { "sh600519", "sz000001" });
Assert(kept.Length == 2 && kept[1].Price == "10.10",
    "empty quote response keeps previous good rows");
var onlyFirst = StockMonitor.MergeRows(cache, Array.Empty<StockMonitor.Row>(), new[] { "sh600519" });
Assert(onlyFirst.Length == 1 && onlyFirst[0].Code == "600519",
    "symbol removed from the watchlist is dropped from the merged rows");

// A boundary stays the same for the full pre-open, break or overnight period.
var attempted = new Dictionary<string, DateTimeOffset>(StringComparer.OrdinalIgnoreCase);
var mainland = new[] { "sh600519" };
var mixed = new[] { "sh600519", "usAAPL" };
var date = new DateTimeOffset(2026, 12, 1, 0, 0, 0, TimeSpan.FromHours(8));
StockMarketSchedule.PollPlan At(int hour, int minute, string[] symbols) =>
    StockMarketSchedule.Plan(symbols, attempted, date.AddHours(hour).AddMinutes(minute));
void Mark(StockMarketSchedule.PollPlan plan)
{
    foreach (var (key, time) in plan.Events) attempted[key] = time;
}
var pre = At(9, 29, mainland);
Assert(pre.Events.Count == 1 && pre.Events.Values.Single() == date.AddHours(9).AddMinutes(29), "one morning pre-open snapshot");
Mark(pre);
Assert(At(9, 29, mainland).Symbols.Length == 0, "pre-open snapshot is deduplicated");
var live = At(9, 30, mixed);
Assert(live.Next == date.AddHours(9).AddMinutes(30).AddSeconds(1), "open market polls once per second");
Mark(live);
Assert(At(10, 0, mixed).Symbols.SequenceEqual(mainland), "live A-shares do not poll closed US symbols");
var lunch = At(11, 30, mainland);
Mark(lunch);
Assert(lunch.Events.Count == 1 && At(12, 0, mainland).Symbols.Length == 0, "one snapshot at lunch");
Assert(At(12, 0, new[] { "sh600519", "sz000001" }).Symbols.SequenceEqual(new[] { "sz000001" }),
    "only a newly added symbol needs the current snapshot");
var afternoon = At(12, 59, mainland);
Assert(afternoon.Events.Count == 1 && At(13, 0, mainland).Events.Count == 0, "afternoon has its own pre-open and live session");
var closed = At(15, 0, mainland);
Mark(closed);
Assert(closed.Events.Count == 1 && At(22, 0, mainland).Symbols.Length == 0, "one closing snapshot");

var hk = StockMarketSchedule.Market.HongKong;
var us = StockMarketSchedule.Market.UnitedStates;
var hkHalf = new DateTimeOffset(2026, 12, 24, 12, 0, 0, date.Offset);
Assert(StockMarketSchedule.At(hk, hkHalf).Phase == StockMarketSchedule.Phase.Pause &&
    StockMarketSchedule.At(hk, hkHalf.AddMinutes(10)).Event == hkHalf.AddMinutes(10), "Hong Kong early close and auction");
var usEarlyClose = new DateTimeOffset(2026, 11, 27, 13, 0, 0, TimeSpan.FromHours(-5));
Assert(StockMarketSchedule.At(us, usEarlyClose.AddMinutes(-1)).Phase == StockMarketSchedule.Phase.Open &&
    StockMarketSchedule.At(us, usEarlyClose.AddDays(2)).Event == usEarlyClose, "US early close survives weekend");
Assert(StockMarketSchedule.At(us, usEarlyClose.AddDays(-1)).Event.Day == 25, "US holiday uses previous close");
var julyOpen = new DateTimeOffset(2026, 7, 6, 13, 30, 0, TimeSpan.Zero);
Assert(StockMarketSchedule.At(us, julyOpen.AddSeconds(-1)).Phase == StockMarketSchedule.Phase.Snapshot &&
    StockMarketSchedule.At(us, julyOpen).Phase == StockMarketSchedule.Phase.Open, "US summer opening follows EDT");
var holiday = new DateTimeOffset(2026, 10, 2, 10, 0, 0, date.Offset);
Assert(StockMarketSchedule.At(StockMarketSchedule.Market.Mainland, holiday).Event.Day == 30, "mainland exchange holiday uses prior close");

using (var bridge = new MiniHttpServer(0, new() { ["/status"] = () => status },
    new(), new() { ["/echo"] = body => body }))
{
    var paths = new System.Collections.Concurrent.ConcurrentQueue<string>();
    bridge.OnRequest = (path, ip) => paths.Enqueue(path);
    bridge.Start();
    using var client = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{bridge.BoundPort}") };
    using var heartbeat = JsonDocument.Parse(await client.GetByteArrayAsync("/status"));
    Assert(heartbeat.RootElement.GetProperty("music_playing").GetBoolean(), "normal heartbeat is served over HTTP");
    using var input = new StringContent("clock settings");
    using var posted = await client.PostAsync("/echo", input);
    Assert(await posted.Content.ReadAsStringAsync() == "clock settings", "normal POST body reaches the handler intact");
    Assert(paths.SequenceEqual(new[] { "/status", "/echo" }), "normal bridge requests report the expected paths");
}

if (failures.Count > 0)
{
    foreach (var failure in failures) Console.Error.WriteLine(failure);
    Console.Error.WriteLine($"{failures.Count} bridge tests failed");
    return 1;
}
Console.WriteLine("all bridge tests passed");
return 0;
