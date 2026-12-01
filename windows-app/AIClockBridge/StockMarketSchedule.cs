using System.Text.Json;

namespace AIClockBridge;

// Times and market days are local to each exchange. The calendar resource is
// also used by the Mac bridge, including early closes.
internal static class StockMarketSchedule
{
    internal enum Market { Mainland, HongKong, UnitedStates }
    internal enum Phase { Open, Snapshot, Pause }
    internal record struct Window(Phase Phase, DateTimeOffset Until, DateTimeOffset Event = default);
    record CalendarDays(HashSet<int> Closed, HashSet<int> HalfDays);
    record Session(DateTimeOffset Open, DateTimeOffset Close,
        DateTimeOffset? LunchStart = null, DateTimeOffset? LunchEnd = null);

    static readonly Dictionary<string, CalendarDays> Calendar = LoadDays();
    static readonly TimeZoneInfo China = TimeZoneInfo.FindSystemTimeZoneById("China Standard Time");
    static readonly TimeZoneInfo NewYork = TimeZoneInfo.FindSystemTimeZoneById("Eastern Standard Time");

    static Dictionary<string, CalendarDays> LoadDays()
    {
        using var source = typeof(StockMarketSchedule).Assembly
            .GetManifestResourceStream("AIClockBridge.StockMarketDays.json");
        var options = new JsonSerializerOptions { PropertyNameCaseInsensitive = true };
        var days = JsonSerializer.Deserialize<Dictionary<string, CalendarDays>>(source!, options)!;
        return new(days, StringComparer.OrdinalIgnoreCase);
    }

    internal static Market MarketFor(string symbol)
    {
        if (symbol.StartsWith("hk", StringComparison.OrdinalIgnoreCase)) return Market.HongKong;
        if (symbol.StartsWith("us", StringComparison.OrdinalIgnoreCase)) return Market.UnitedStates;
        return Market.Mainland;
    }

    static Session OnDate(Market market, TimeZoneInfo zone, DateOnly date)
    {
        var days = Calendar[market.ToString()];
        var key = date.Year * 10000 + date.Month * 100 + date.Day;
        if (date.DayOfWeek is DayOfWeek.Saturday or DayOfWeek.Sunday || days.Closed.Contains(key))
            return null;
        DateTimeOffset At(int hour, int minute = 0)
        {
            var local = date.ToDateTime(new TimeOnly(hour, minute));
            return new DateTimeOffset(local, zone.GetUtcOffset(local));
        }
        var open = At(9, 30);
        var half = days.HalfDays.Contains(key);
        return market switch
        {
            Market.Mainland => new(open, At(15), At(11, 30), At(13)),
            Market.HongKong when !half => new(open, At(16), At(12), At(13)),
            Market.HongKong => new(open, At(12)),
            _ => new(open, At(half ? 13 : 16)),
        };
    }

    internal static Window At(Market market, DateTimeOffset now)
    {
        var zone = market == Market.UnitedStates ? NewYork : China;
        var today = DateOnly.FromDateTime(TimeZoneInfo.ConvertTime(now, zone).DateTime);
        var session = OnDate(market, zone, today);
        DateTimeOffset Final(Session s) => market == Market.HongKong ? s.Close.AddMinutes(10) : s.Close;
        if (session != null)
        {
            var preopen = session.Open.AddMinutes(-1);
            if (now >= preopen && now < session.Open) return new(Phase.Snapshot, session.Open, preopen);
            if (now >= session.Open && now < session.Close)
            {
                if (session.LunchStart is {} lunch && session.LunchEnd is {} afternoon)
                {
                    if (now < lunch) return new(Phase.Open, lunch);
                    var preAfternoon = afternoon.AddMinutes(-1);
                    if (now < preAfternoon) return new(Phase.Snapshot, preAfternoon, lunch);
                    if (now < afternoon) return new(Phase.Snapshot, afternoon, preAfternoon);
                }
                return new(Phase.Open, session.Close);
            }
            if (now >= session.Close && now < Final(session)) return new(Phase.Pause, Final(session));
        }
        var previous = session;
        var previousDay = today;
        while (previous == null || Final(previous) > now)
        {
            previousDay = previousDay.AddDays(-1);
            previous = OnDate(market, zone, previousDay);
        }
        var next = session;
        var nextDay = today;
        while (next == null || next.Open.AddMinutes(-1) <= now)
        {
            nextDay = nextDay.AddDays(1);
            next = OnDate(market, zone, nextDay);
        }
        return new(Phase.Snapshot, next.Open.AddMinutes(-1), Final(previous));
    }

    internal record PollPlan(string[] Symbols, Dictionary<string, DateTimeOffset> Events, DateTimeOffset Next);

    internal static PollPlan Plan(string[] watchlist, Dictionary<string, DateTimeOffset> attempted, DateTimeOffset now)
    {
        // Recheck the local clock occasionally after sleep or a time change.
        var next = now.AddMinutes(1);
        var due = new List<string>();
        var events = new Dictionary<string, DateTimeOffset>(StringComparer.OrdinalIgnoreCase);
        foreach (var group in watchlist.GroupBy(MarketFor))
        {
            var window = At(group.Key, now);
            if (window.Until < next) next = window.Until;
            if (window.Phase == Phase.Open)
            {
                due.AddRange(group);
                if (now.AddSeconds(1) < next) next = now.AddSeconds(1);
            }
            else if (window.Phase == Phase.Snapshot)
            {
                foreach (var symbol in group)
                {
                    if (attempted.TryGetValue(symbol, out var last) && last == window.Event) continue;
                    due.Add(symbol);
                    events[symbol] = window.Event;
                }
            }
        }
        return new(due.ToArray(), events, next);
    }
}
