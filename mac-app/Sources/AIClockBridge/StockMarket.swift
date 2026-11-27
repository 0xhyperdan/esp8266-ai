import Foundation

/// Regular trading hours are interpreted in the exchange's time zone.
/// A snapshot's timestamp identifies one pre-open or completed trading day,
/// including across sleep and weekends. Unlisted years use regular weekdays.
enum StockMarket: CaseIterable, Hashable {
    case mainland
    case hongKong
    case unitedStates

    /// Tencent-style symbols use a lowercase market prefix (`sh600519`,
    /// `hk00700`, `usAAPL`). Prefixes are case-insensitive; anything else is
    /// treated as a mainland symbol.
    init(symbol: String) {
        let normalized = symbol.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if normalized.hasPrefix("hk") {
            self = .hongKong
        } else if normalized.hasPrefix("us") {
            self = .unitedStates
        } else {
            self = .mainland
        }
    }

    /// Returns the phase at `now` and a strictly future `until` date for the
    /// next phase boundary.
    func window(at now: Date) -> StockMarketWindow {
        let calendar = exchangeCalendar
        let today = calendar.startOfDay(for: now)
        let todaySession = session(on: today, calendar: calendar)

        if let session = todaySession {
            let preopen = session.open.addingTimeInterval(-60)
            if now >= preopen, now < session.close {
                if now < session.open {
                    return StockMarketWindow(
                        phase: .snapshot(preopen), until: session.open)
                }

                let morningClose = session.morningClose ?? session.close
                if now < morningClose {
                    return StockMarketWindow(phase: .open, until: morningClose)
                }

                if let afternoonOpen = session.afternoonOpen {
                    let afternoonPreopen = afternoonOpen.addingTimeInterval(-60)
                    if now < afternoonPreopen {
                        return StockMarketWindow(
                            phase: .pause, until: afternoonPreopen)
                    }
                    if now < afternoonOpen {
                        return StockMarketWindow(
                            phase: .snapshot(afternoonPreopen),
                            until: afternoonOpen)
                    }
                }

                return StockMarketWindow(phase: .open, until: session.close)
            }
            let finalQuote = closingQuoteDate(for: session)
            if now >= session.close, now < finalQuote {
                return StockMarketWindow(phase: .pause, until: finalQuote)
            }
        }

        // Before the morning pre-open, after the final close, on weekends, or
        // on holidays: show the previous actual session's close.
        let previousClose = previousSessionClose(
            onOrBefore: now, today: today, todaySession: todaySession,
            calendar: calendar)
        let nextPreopen = nextSessionPreopen(
            after: now, today: today, todaySession: todaySession,
            calendar: calendar)
        return StockMarketWindow(
            phase: .snapshot(previousClose), until: nextPreopen)
    }

    // MARK: - Exchange calendar

    private var timeZone: TimeZone {
        switch self {
        case .mainland:
            return TimeZone(identifier: "Asia/Shanghai")!
        case .hongKong:
            return TimeZone(identifier: "Asia/Hong_Kong")!
        case .unitedStates:
            return TimeZone(identifier: "America/New_York")!
        }
    }

    private var exchangeCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    private struct Session {
        let open: Date
        /// Nil for markets/days without a lunch break.
        let morningClose: Date?
        let afternoonOpen: Date?
        let close: Date
    }

    private func closingQuoteDate(for session: Session) -> Date {
        // HKEX matches its closing auction at a random time in the final two minutes.
        // Take the closing quote once the result is available on both full and half days.
        // https://www.hkex.com.hk/Global/Exchange/FAQ/Securities-Market/Trading/CAS?sc_lang=en
        session.close.addingTimeInterval(self == .hongKong ? 10 * 60 : 0)
    }

    /// Builds the session for a local calendar day, or nil when the day is a
    /// weekend or a listed holiday.
    private func session(on day: Date, calendar: Calendar) -> Session? {
        let parts = calendar.dateComponents(
            [.year, .month, .day, .weekday], from: day)
        guard let year = parts.year, let month = parts.month,
              let dayNumber = parts.day, let weekday = parts.weekday else {
            return nil
        }

        // Calendar.weekday: 1 = Sunday, 7 = Saturday.
        guard weekday != 1, weekday != 7 else { return nil }

        let isClosed = tables.closed[year]?[month]?.contains(dayNumber) == true
        guard !isClosed else { return nil }
        let isHalfDay = tables.halfDays[year]?[month]?.contains(dayNumber) == true

        func localTime(_ hour: Int, _ minute: Int) -> Date {
            // Exchange session times are not inside a DST transition gap.
            return calendar.date(from: DateComponents(
                year: year, month: month, day: dayNumber,
                hour: hour, minute: minute, second: 0))!
        }

        switch self {
        case .mainland:
            return Session(
                open: localTime(9, 30),
                morningClose: localTime(11, 30),
                afternoonOpen: localTime(13, 0),
                close: localTime(15, 0))
        case .hongKong:
            if isHalfDay {
                return Session(
                    open: localTime(9, 30),
                    morningClose: nil,
                    afternoonOpen: nil,
                    close: localTime(12, 0))
            }
            return Session(
                open: localTime(9, 30),
                morningClose: localTime(12, 0),
                afternoonOpen: localTime(13, 0),
                close: localTime(16, 0))
        case .unitedStates:
            return Session(
                open: localTime(9, 30),
                morningClose: nil,
                afternoonOpen: nil,
                close: localTime(isHalfDay ? 13 : 16, 0))
        }
    }

    private func previousSessionClose(
        onOrBefore now: Date,
        today: Date,
        todaySession: Session?,
        calendar: Calendar
    ) -> Date {
        if let session = todaySession, closingQuoteDate(for: session) <= now {
            return closingQuoteDate(for: session)
        }

        // Bounded search: the bundled calendars never close more than two
        // consecutive weeks, and unlisted years have a session every weekday.
        var day = calendar.date(byAdding: .day, value: -1, to: today)!
        for _ in 0..<31 {
            if let session = session(on: day, calendar: calendar) {
                return closingQuoteDate(for: session)
            }
            day = calendar.date(byAdding: .day, value: -1, to: day)!
        }

        // Unreachable with the weekday fallback; keeps the function total.
        return now
    }

    private func nextSessionPreopen(
        after now: Date,
        today: Date,
        todaySession: Session?,
        calendar: Calendar
    ) -> Date {
        if let session = todaySession {
            let preopen = session.open.addingTimeInterval(-60)
            if preopen > now {
                return preopen
            }
        }

        var day = calendar.date(byAdding: .day, value: 1, to: today)!
        for _ in 0..<31 {
            if let session = session(on: day, calendar: calendar) {
                return session.open.addingTimeInterval(-60)
            }
            day = calendar.date(byAdding: .day, value: 1, to: day)!
        }

        // Unreachable with the weekday fallback; keeps `until` strictly future.
        return now.addingTimeInterval(60)
    }

    // MARK: - Holiday tables

    private struct HolidayTables {
        /// year -> month -> closed weekday day numbers
        let closed: [Int: [Int: Set<Int>]]
        /// year -> month -> half-day weekday day numbers
        let halfDays: [Int: [Int: Set<Int>]]
    }

    private var tables: HolidayTables {
        switch self {
        case .mainland: return Self.mainlandTables
        case .hongKong: return Self.hongKongTables
        case .unitedStates: return Self.usTables
        }
    }

    // Sources for the bundled weekday tables (checked 2026-11). Weekends are
    // omitted because they are always closed, including makeup workdays.
    //
    // Mainland 2026: SSE 2026 annual closure schedule.
    // https://www.sse.com.cn/disclosure/dealinstruc/closed/c/c_20251222_10802510.shtml
    // Inclusive ranges: Jan 1–3, Feb 15–23, Apr 4–6, May 1–5, Jun 19–21,
    // Sep 25–27, Oct 1–7.
    //
    // Mainland 2027: State Council General Office 2027 holiday arrangement
    // (provisional statutory dates, not a final exchange schedule), as
    // reposted by the National Forestry and Grassland Administration:
    // https://www.forestry.gov.cn/lyj/1/szxx/20261105/695102.html
    // Ranges: Jan 1–3, Feb 5–13, Apr 3–5, May 1–5, Jun 9, Sep 15, Oct 1–7.
    //
    // Hong Kong: HKEX circulars CT/075/25 (2026) and CT/077/26 (2027).
    // 2026 closed: Jan 1, Feb 17–19, Apr 3/6/7, May 1/25, Jun 19, Jul 1,
    // Oct 1/19, Dec 25. Half days: Feb 16, Dec 24, Dec 31.
    // 2027 closed: Jan 1, Feb 8/9, Mar 26/29, Apr 5, May 13, Jun 9, Jul 1,
    // Sep 16, Oct 1/8, Dec 27. Half days: Feb 5, Dec 24, Dec 31.
    //
    // United States: NYSE hours and calendars.
    // https://www.nyse.com/trade/hours-calendars
    // 2026 closed: Jan 1/19, Feb 16, Apr 3, May 25, Jun 19, Jul 3, Sep 7,
    // Nov 26, Dec 25. Half days: Nov 27, Dec 24.
    // 2027 closed: Jan 1/18, Feb 15, Mar 26, May 31, Jun 18, Jul 5, Sep 6,
    // Nov 25, Dec 24. Half day: Nov 26.
    // 2028 closed: Jan 17, Feb 21, Apr 14, May 29, Jun 19, Jul 4, Sep 4,
    // Nov 23, Dec 25. Half days: Jul 3, Nov 24.
    private static let mainlandTables = HolidayTables(
        closed: [
            2026: [
                1: [1, 2],
                2: [16, 17, 18, 19, 20, 23],
                4: [6],
                5: [1, 4, 5],
                6: [19],
                9: [25],
                10: [1, 2, 5, 6, 7],
            ],
            2027: [
                1: [1],
                2: [5, 8, 9, 10, 11, 12],
                4: [5],
                5: [3, 4, 5],
                6: [9],
                9: [15],
                10: [1, 4, 5, 6, 7],
            ],
        ],
        halfDays: [:])

    private static let hongKongTables = HolidayTables(
        closed: [
            2026: [
                1: [1],
                2: [17, 18, 19],
                4: [3, 6, 7],
                5: [1, 25],
                6: [19],
                7: [1],
                10: [1, 19],
                12: [25],
            ],
            2027: [
                1: [1],
                2: [8, 9],
                3: [26, 29],
                4: [5],
                5: [13],
                6: [9],
                7: [1],
                9: [16],
                10: [1, 8],
                12: [27],
            ],
        ],
        halfDays: [
            2026: [2: [16], 12: [24, 31]],
            2027: [2: [5], 12: [24, 31]],
        ])

    private static let usTables = HolidayTables(
        closed: [
            2026: [
                1: [1, 19], 2: [16], 4: [3], 5: [25], 6: [19],
                7: [3], 9: [7], 11: [26], 12: [25],
            ],
            2027: [
                1: [1, 18], 2: [15], 3: [26], 5: [31], 6: [18],
                7: [5], 9: [6], 11: [25], 12: [24],
            ],
            2028: [
                1: [17], 2: [21], 4: [14], 5: [29], 6: [19],
                7: [4], 9: [4], 11: [23], 12: [25],
            ],
        ],
        halfDays: [
            2026: [11: [27], 12: [24]],
            2027: [11: [26]],
            2028: [7: [3], 11: [24]],
        ])
}

struct StockMarketWindow {
    let phase: StockTradingPhase
    let until: Date
}

enum StockTradingPhase: Equatable {
    case open
    case snapshot(Date)
    case pause
}
