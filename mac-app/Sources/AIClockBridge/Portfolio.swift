import Foundation

enum QuoteCurrency: String, Codable, CaseIterable {
    case cny = "CNY", hkd = "HKD", usd = "USD"

    static func standard(for symbol: String) -> Self {
        switch StockMarket(symbol: symbol) {
        case .mainland: return .cny
        case .hongKong: return .hkd
        case .unitedStates: return .usd
        }
    }
}

struct PortfolioHolding: Codable, Equatable {
    let symbol: String
    let unitCost: Decimal
    let quantity: Decimal
    let currency: QuoteCurrency

    struct Input {
        var symbol = ""
        var cost = ""
        var quantity = ""
        var currency: QuoteCurrency?
    }

    struct InputError: LocalizedError {
        let row: Int
        let message: String
        var errorDescription: String? { "第 \(row + 1) 行：\(message)" }
    }

    static func validate(_ inputs: [Input]) throws -> [PortfolioHolding] {
        var seen = Set<String>()
        var positions: [PortfolioHolding] = []
        for (index, input) in inputs.enumerated() {
            let symbol = StockMonitor.normalize(input.symbol.trimmingCharacters(in: .whitespacesAndNewlines))
            let cost = input.cost.trimmingCharacters(in: .whitespacesAndNewlines)
            let quantity = input.quantity.trimmingCharacters(in: .whitespacesAndNewlines)
            if symbol.isEmpty && cost.isEmpty && quantity.isEmpty { continue }
            guard isValidSymbol(symbol) else {
                throw InputError(row: index, message: "请输入带市场前缀的代码，例如 sh600519、hk00700 或 usAAPL。")
            }
            guard seen.insert(symbol).inserted else {
                throw InputError(row: index, message: "代码重复，请合并为一笔持仓并填写平均成本。")
            }
            guard let unitCost = inputNumber(cost) else {
                throw InputError(row: index, message: "成本价须为零或正数，最多 8 位小数。")
            }
            guard let units = inputNumber(quantity), units > 0 else {
                throw InputError(row: index, message: "持仓数量须大于零，最多 8 位小数。")
            }
            positions.append(Self(symbol: symbol, unitCost: unitCost, quantity: units,
                                  currency: input.currency ?? .standard(for: symbol)))
        }
        return positions
    }

    static func isValidSymbol(_ symbol: String) -> Bool {
        symbol.count <= 16 && symbol.range(
            of: #"^(?:(?:sh|sz|bj)[0-9]{6}|hk[0-9]{5}|us[A-Z][A-Z0-9]*(?:[.-][A-Z0-9]+)*)$"#,
            options: .regularExpression) != nil
    }

    private static func inputNumber(_ text: String) -> Decimal? {
        guard text.range(of: #"^[0-9]{1,12}(?:\.[0-9]{1,8})?$"#, options: .regularExpression) != nil
        else { return nil }
        return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
    }
}

/// One small device frame. Values use the quotation currency and are calculated
/// on the bridge with decimal arithmetic. Cost basis per share stays on the Mac.
struct PortfolioPage: Codable, Equatable {
    enum State: String, Codable { case empty, waiting, live, snapshot, stale }
    struct Row: Codable, Equatable {
        let code: String
        var name: String? = nil
        var nameBitmap: Data? = nil // 64 × 16, one bit per pixel, MSB first.
        var market: String? = nil
        let pnl: String
        let pct: String
        let dir: Int
        var dailyPnl: String? = nil
        var dailyDir: Int? = nil
    }

    let state: State
    let currency: String
    let pnl: String
    let pct: String
    let dir: Int
    let value: String
    let cost: String
    let rows: [Row]
    let page: Int
    let pages: Int
    var dailyPnl: String? = nil
    var dailyPct: String? = nil
    var dailyDir: Int? = nil

    static let empty = Self(state: .empty, currency: "", pnl: "--", pct: "--", dir: 0,
                            value: "--", cost: "--", rows: [], page: 1, pages: 1)
}

enum PortfolioValuation {
    static let pageDuration: TimeInterval = 8

    static func page(holdings: [PortfolioHolding], quotes: [String: StockMonitor.Row],
                     companyNames: [String: String] = [:],
                     at date: Date, elapsed: TimeInterval) -> PortfolioPage {
        guard !holdings.isEmpty else { return .empty }
        let groups = Dictionary(grouping: holdings, by: \.currency)
        let currencies = QuoteCurrency.allCases.filter { groups[$0] != nil }
        let pageCount = currencies.reduce(0) { $0 + ((groups[$1]?.count ?? 0) + 1) / 2 }
        let pageIndex = Int(max(0, elapsed) / pageDuration) % pageCount
        var start = 0
        for currency in currencies {
            let positions = groups[currency]!
            let count = (positions.count + 1) / 2
            if pageIndex < start + count {
                return makePage(positions, currency: currency, quotes: quotes, companyNames: companyNames, at: date,
                                rowOffset: (pageIndex - start) * 2, index: pageIndex, count: pageCount)
            }
            start += count
        }
        return .empty
    }

    private static func makePage(_ holdings: [PortfolioHolding], currency: QuoteCurrency,
                                 quotes: [String: StockMonitor.Row], companyNames: [String: String], at date: Date,
                                 rowOffset: Int, index: Int, count: Int) -> PortfolioPage {
        var cost: Decimal = 0
        var value: Decimal = 0
        var previousValue: Decimal = 0
        var dailyTotal: Decimal = 0
        var dailyComplete = true
        var groupDay: Int?
        var rows: [PortfolioPage.Row] = []
        var missing = false
        var stale = false
        var open = false
        let markets = Set(holdings.map { StockMarket(symbol: $0.symbol) })
        let windows = Dictionary(uniqueKeysWithValues: markets.map { ($0, $0.window(at: date)) })
        let tradingDays = Dictionary(uniqueKeysWithValues: markets.compactMap { market in
            market.tradingDay(at: date).map { (market, $0) }
        })
        for (i, holding) in holdings.enumerated() {
            let basis = holding.unitCost * holding.quantity
            cost += basis
            let quote = quotes[holding.symbol]
            let market = StockMarket(symbol: holding.symbol)
            let window = windows[market]!
            open = open || window.phase == .open
            var gain: Decimal?
            var dailyGain: Decimal?
            if let quote, let price = Decimal(string: quote.price, locale: Locale(identifier: "en_US_POSIX")),
               price > 0, !price.isNaN {
                let markedValue = price * holding.quantity
                value += markedValue
                gain = markedValue - basis
                if let day = quote.quoteDay, day == tradingDays[market],
                   let close = quote.previousClose.flatMap({ Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }),
                   !close.isNaN, close > 0 {
                    let reference = close * holding.quantity
                    let change = markedValue - reference
                    dailyGain = change
                    dailyTotal += change
                    previousValue += reference
                    if let groupDay, groupDay != day { dailyComplete = false }
                    groupDay = day
                }
                if !window.hasCurrentQuote(receivedAt: quote.receivedAt, now: date) { stale = true }
            } else {
                missing = true
            }
            if dailyGain == nil { dailyComplete = false }
            if (rowOffset..<(rowOffset + 2)).contains(i) {
                // Bound UTF-8 and JSON escaping on the 2 KiB USB line.
                let name = StockMonitor.preferredName(for: quote, lookup: companyNames[holding.symbol])
                    .map { String($0.unicodeScalars.prefix(48)) }
                rows.append(.init(code: StockMonitor.displayCode(holding.symbol),
                                  name: name, nameBitmap: name.flatMap(StockMonitor.portfolioNameBitmap),
                                  market: String(holding.symbol.prefix(2)).uppercased(),
                                  pnl: amount(gain, signed: true), pct: rate(gain, basis),
                                  dir: direction(gain), dailyPnl: amount(dailyGain, signed: true),
                                  dailyDir: direction(dailyGain)))
            }
        }
        // An unpriced holding must never silently turn a subtotal into the account total.
        let gain: Decimal? = missing ? nil : value - cost
        let dailyGain = dailyComplete ? dailyTotal : nil
        let state: PortfolioPage.State
        if missing { state = .waiting }
        else if stale { state = .stale }
        else { state = open ? .live : .snapshot }
        return .init(state: state, currency: currency.rawValue, pnl: amount(gain, signed: true),
                     pct: rate(gain, cost), dir: direction(gain),
                     value: amount(missing ? nil : value), cost: amount(cost),
                     rows: rows, page: index + 1, pages: count,
                     dailyPnl: amount(dailyGain, signed: true), dailyPct: rate(dailyGain, previousValue),
                     dailyDir: direction(dailyGain))
    }

    private static func direction(_ value: Decimal?) -> Int {
        guard let value else { return 0 }
        return value > 0 ? 1 : value < 0 ? -1 : 0
    }

    private static func rate(_ gain: Decimal?, _ basis: Decimal) -> String {
        guard let gain, basis > 0 else { return "--" }
        return amount(gain / basis * 100, signed: true) + "%"
    }

    /// Keep text bounded for the 240 px panel. Scale only the displayed value.
    private static func amount(_ value: Decimal?, signed: Bool = false) -> String {
        guard let value, !value.isNaN else { return "--" }
        let magnitude = abs(value)
        var scaled = magnitude
        var suffix = ""
        if magnitude >= 1_000_000 {
            for unit in ["K", "M", "B", "T"] {
                scaled /= 1_000
                suffix = unit
                if scaled < 1_000 { break }
            }
        }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 2, .plain)
        let sign = rounded == 0 ? "" : (value < 0 ? "-" : signed ? "+" : "")
        if rounded >= 1_000_000 {
            return sign + String(format: "%.1e", NSDecimalNumber(decimal: magnitude).doubleValue)
        }
        let parts = NSDecimalNumber(decimal: rounded).stringValue.split(separator: ".")
        let whole = String(parts[0])
        let fraction = parts.count > 1 ? String(parts[1]) : ""
        return sign + whole + "." + fraction.padding(toLength: 2, withPad: "0", startingAt: 0) + suffix
    }
}
