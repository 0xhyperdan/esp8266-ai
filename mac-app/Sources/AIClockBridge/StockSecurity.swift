import Foundation

struct StockSecurity: Equatable {
    let symbol: String
    let name: String

    var code: String { StockMonitor.displayCode(symbol) }
    var identityKey: String { symbol.replacingOccurrences(of: "-", with: ".") }

    var market: String {
        switch symbol.prefix(2) {
        case "sh": return "沪市"
        case "sz": return "深市"
        case "bj": return "北交所"
        case "hk": return "港股"
        default: return "美股"
        }
    }

    static func qualifiedSymbol(_ query: String) -> String? {
        // USB and USO are bare tickers. A single-case US prefix is tried only
        // after the directory has ruled out a literal ticker.
        if query.lowercased().hasPrefix("us") && (query == query.uppercased() || query == query.lowercased()) { return nil }
        let symbol = StockMonitor.normalize(query)
        return PortfolioHolding.isValidSymbol(symbol) ? symbol : nil
    }

    func matchesCode(_ query: String) -> Bool {
        func comparable(_ value: String) -> String {
            value.uppercased().replacingOccurrences(of: "-", with: ".")
        }
        if let qualified = Self.qualifiedSymbol(query) { return comparable(symbol) == comparable(qualified) }
        return comparable(code) == comparable(query)
    }

    static func directoryResults(in data: Data) -> [Self]? {
        let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: gbk),
              let start = text.range(of: "v_hint=") else { return nil }
        let literal = text[start.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "; \r\n\t"))
        guard let records = try? JSONDecoder().decode(String.self, from: Data(literal.utf8)) else { return nil }
        var shares: [Self] = [], other: [Self] = []
        var seen = Set<String>()
        for record in records.split(separator: "^") {
            let fields = record.components(separatedBy: "~")
            guard fields.count >= 3 else { continue }
            let exchange = fields[0].lowercased()
            guard ["sh", "sz", "bj", "hk", "us"].contains(exchange) else { continue }
            var ticker = fields[1].uppercased()
            if exchange == "us" {
                // The last component denotes a venue in AAPL.OQ and BRK.B.N.
                if let dot = ticker.lastIndex(of: "."),
                   ["OQ", "N", "O", "P", "AM", "PK", "PS", "OB"].contains(String(ticker[ticker.index(after: dot)...])) {
                    ticker = String(ticker[..<dot])
                }
            }
            let symbol = StockMonitor.normalize(exchange + ticker)
            let name = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
            guard PortfolioHolding.isValidSymbol(symbol), !name.isEmpty, name != "--" else { continue }
            let security = Self(symbol: symbol, name: name)
            guard seen.insert(security.identityKey).inserted else { continue }
            if fields.last?.hasPrefix("GP") == true { shares.append(security) }
            else { other.append(security) }
        }
        return shares + other
    }
}

struct StockSearchResults {
    let matches: [StockSecurity]
    let exactCode: StockSecurity?
    let directoryAvailable: Bool

    init(query: String, directory: [StockSecurity]?, cached: [StockSecurity]) {
        let qualified = StockSecurity.qualifiedSymbol(query) != nil
        let local = cached.filter {
            qualified ? $0.matchesCode(query) : $0.name.localizedCaseInsensitiveContains(query) ||
                                                $0.code.localizedCaseInsensitiveContains(query)
        }
        var seen = Set<String>()
        let all = ((directory ?? []) + local).filter {
            (!qualified || $0.matchesCode(query)) && seen.insert($0.identityKey).inserted
        }
        let exact = all.filter { $0.matchesCode(query) }
        // A local watchlist is a partial directory: a cached bare code may
        // share its digits with a security on another exchange.
        let confirmed = qualified || directory?.contains(where: { $0.matchesCode(query) }) == true
        exactCode = exact.count == 1 && confirmed ? exact[0] : nil
        directoryAvailable = directory != nil
        let exactNames = all.filter { !$0.matchesCode(query) && $0.name == query }
        matches = exact + exactNames + all.filter { !$0.matchesCode(query) && $0.name != query }
    }
}
