import AppKit
import Foundation

// Watchlist quotes from Tencent's free endpoint (no key, realtime for A-shares,
// supports sh/sz/hk/us prefixes in one batch request, GBK-encoded response):
//   https://qt.gtimg.cn/q=sh600519,hk00700,usAAPL
// The device and the mirror both render the pre-formatted strings.
// The ASCII-only firmware draws the code
// itself and receives each CJK company name as an RGB565 strip from the Mac.
final class StockMonitor {
    struct Row: Codable {
        let symbol: String // full Tencent symbol, including the exchange
        let code: String  // ASCII display code: "600519", "00700", "AAPL"
        let name: String  // CJK name, rendered for the mirror and device strip
        let price: String // pre-formatted
        let pct: String   // "+1.24%"
        let up: Int       // 1 rising / -1 falling / 0 flat
    }

    static let symbolsKey = "stock_symbols"
    /// Comma-separated Tencent symbols ("sh600519,hk00700,usAAPL").
    static var symbols: [String] {
        get { readSymbols(from: .standard) }
        set { UserDefaults.standard.set(newValue.joined(separator: ","), forKey: symbolsKey) }
    }

    private static func readSymbols(from defaults: UserDefaults) -> [String] {
        let raw = defaults.string(forKey: symbolsKey) ?? "sh000001"
        return raw.replacingOccurrences(of: "，", with: ",")
            .split(separator: ",")
            .map { normalize(String($0)) }
            .filter { !$0.isEmpty }
    }

    /// Market prefix must be lowercase but the US ticker must stay UPPERCASE
    /// ("usaapl" gets v_pv_none_match back), so normalize both halves.
    /// HK codes must be zero-padded to 5 digits ("hk1810" -> "hk01810",
    /// otherwise Tencent returns v_pv_none_match).
    static func normalize(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.count > 2 else { return t.lowercased() }
        let prefix = t.prefix(2).lowercased()
        var body = String(t.dropFirst(2)).uppercased()
        if prefix == "hk", body.count < 5, body.allSatisfy({ $0.isNumber }) {
            body = String(repeating: "0", count: 5 - body.count) + body
        }
        return prefix + body
    }

    private struct QuoteCache: Codable {
        var quotes: [String: Row] = [:]
        var lastSnapshot: [String: Date] = [:]
    }

    private static let cacheKey = "stock_quote_cache_v1"
    private let defaults: UserDefaults
    private let session: URLSession
    private let now: () -> Date
    private var cache: QuoteCache
    private var watchlist: [String] = []
    private let lock = NSLock()
    private var rows: [Row] = []
    private var timer: Timer?
    private var activeTask: URLSessionDataTask?
    private var requestGeneration = 0
    private(set) var isRunning = false

    // The device's font is ASCII-only, so CJK company names go down as Mac-
    // rendered RGB565 strips (same trick as the music title strip): one
    // NAME_W x NAME_H strip per row, wire format [1 byte count][strips...].
    // names_rev in /stock tells the device when to re-fetch.
    static let nameW = 156, nameH = 16
    private var namesRev = 0
    private var namesData = Data([0])
    private var namesV2Data = Data([0])
    private var lastNamesKey = ""

    init(defaults: UserDefaults = .standard, session: URLSession = .shared,
         now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.session = session
        self.now = now
        cache = defaults.data(forKey: Self.cacheKey).flatMap {
            try? JSONDecoder().decode(QuoteCache.self, from: $0)
        } ?? QuoteCache()
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        watchlist = Self.readSymbols(from: defaults)
        publishQuotes()
        poll()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        timer?.invalidate()
        timer = nil
        activeTask?.cancel()
        activeTask = nil
        requestGeneration += 1
        saveCache()
    }

    func updateSymbols(_ symbols: [String]) {
        defaults.set(symbols.joined(separator: ","), forKey: Self.symbolsKey)
        watchlist = Self.readSymbols(from: defaults)
        let retained = Set(watchlist)
        cache.quotes = cache.quotes.filter { retained.contains($0.key) }
        cache.lastSnapshot = cache.lastSnapshot.filter { retained.contains($0.key) }
        publishQuotes()
        saveCache()
        poll()
    }

    private func publishQuotes() {
        let latest = watchlist.compactMap { cache.quotes[$0] }
        lock.lock()
        rows = latest
        lock.unlock()
        renderNamesIfNeeded(latest)
    }

    private func saveCache() {
        if let data = try? JSONEncoder().encode(cache) {
            defaults.set(data, forKey: Self.cacheKey)
        }
    }

    var snapshot: [Row] {
        lock.lock()
        defer { lock.unlock() }
        return rows
    }

    func jsonData() -> Data {
        lock.lock()
        let stocks = rows.map { r -> [String: Any] in
            ["code": r.code, "name": r.name, "price": r.price, "pct": r.pct, "up": r.up]
        }
        let rev = namesRev
        lock.unlock()
        let dict: [String: Any] = ["stocks": stocks, "names_rev": rev]
        return (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
    }

    /// [1 byte count][NAME_W x NAME_H RGB565 big-endian per row...]
    func namesRGB565() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return namesData
    }

    /// Name-left layout used by firmware 0.4.9 and later.
    func namesV2RGB565() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return namesV2Data
    }

    /// Atomically captures the revision and pixels used by the wired transfer.
    /// Keeping them under one lock prevents a new quote refresh from pairing an
    /// old revision with newly rendered name strips.
    func namesV2Snapshot() -> (revision: Int, data: Data) {
        lock.lock()
        defer { lock.unlock() }
        return (namesRev, namesV2Data)
    }

    private func renderNamesIfNeeded(_ parsed: [Row]) {
        let key = parsed.prefix(5).map { $0.name }.joined(separator: "\n")
        lock.lock()
        let dirty = key != lastNamesKey
        lock.unlock()
        guard dirty else { return }
        var data = Data([UInt8(min(parsed.count, 5))])
        var v2Data = Data([UInt8(min(parsed.count, 5))])
        for row in parsed.prefix(5) {
            let emptyStrip = Data(count: Self.nameW * Self.nameH * 2)
            data.append(Self.renderNameStrip(row.name, alignment: .right, fontSize: 12) ?? emptyStrip)
            v2Data.append(Self.renderNameStrip(row.name, alignment: .left, fontSize: 13) ?? emptyStrip)
        }
        lock.lock()
        lastNamesKey = key
        namesData = data
        namesV2Data = v2Data
        namesRev += 1
        lock.unlock()
    }

    private static func renderNameStrip(_ name: String, alignment: NSTextAlignment,
                                        fontSize: CGFloat) -> Data? {
        let w = nameW, h = nameH
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        (name as NSString).draw(in: NSRect(x: 0, y: 1, width: w, height: h - 1), withAttributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: NSColor(white: 0.72, alpha: 1),
            .paragraphStyle: style,
        ])
        NSGraphicsContext.restoreGraphicsState()
        guard let rendered = ctx.data else { return nil }
        let px = rendered.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var out = Data(capacity: w * h * 2)
        for i in 0..<(w * h) {
            let v = (UInt16(px[i * 4] & 0xF8) << 8) | (UInt16(px[i * 4 + 1] & 0xFC) << 3)
                | UInt16(px[i * 4 + 2] >> 3)
            out.append(UInt8((v >> 8) & 0xFF))
            out.append(UInt8(v & 0xFF))
        }
        return out
    }

    private func poll() {
        timer?.invalidate()
        timer = nil
        guard isRunning, !watchlist.isEmpty else { return }

        let date = now()
        let nextSecond = date.addingTimeInterval(1)
        var nextCheck = Date.distantFuture
        var due = Set<String>()
        var snapshots: [String: Date] = [:]
        for (market, symbols) in Dictionary(grouping: watchlist, by: StockMarket.init(symbol:)) {
            let window = market.window(at: date)
            nextCheck = min(nextCheck, window.until)
            switch window.phase {
            case .open:
                due.formUnion(symbols)
                nextCheck = min(nextCheck, nextSecond)
            case .snapshot(let event):
                for symbol in symbols where cache.lastSnapshot[symbol] != event {
                    due.insert(symbol)
                    snapshots[symbol] = event
                }
            case .pause:
                break
            }
        }

        if !due.isEmpty {
            if activeTask == nil {
                fetch(symbols: watchlist.filter { due.remove($0) != nil }, snapshots: snapshots)
            } else {
                // The last live request may still be in flight at the closing bell.
                nextCheck = min(nextCheck, nextSecond)
            }
        }
        let fireDate = Date(timeIntervalSinceNow: max(0, nextCheck.timeIntervalSince(now())))
        let timer = Timer(fire: fireDate, interval: 0, repeats: false) { [weak self] _ in self?.poll() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func fetch(symbols: [String], snapshots: [String: Date]) {
        guard let url = Self.quoteURL(for: symbols) else { return }
        requestGeneration += 1
        let generation = requestGeneration
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            let parsed: [Row]
            if error == nil, let data, let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
                let text = String(data: data, encoding: gbk) ?? String(data: data, encoding: .isoLatin1) ?? ""
                parsed = Self.parse(text: text, order: symbols)
            } else {
                parsed = []
            }
            DispatchQueue.main.async {
                guard let self, self.isRunning, self.requestGeneration == generation else { return }
                self.activeTask = nil
                let current = Set(self.watchlist)
                for row in parsed where current.contains(row.symbol) {
                    self.cache.quotes[row.symbol] = row
                }
                self.publishQuotes()
                if !snapshots.isEmpty {
                    for (symbol, event) in snapshots where current.contains(symbol) {
                        self.cache.lastSnapshot[symbol] = event
                    }
                    self.saveCache()
                }
            }
        }
        activeTask = task
        task.resume()
    }

    static func quoteURL(for symbols: [String]) -> URL? {
        guard !symbols.isEmpty else { return nil }
        return URL(string: "https://qt.gtimg.cn/q=" + symbols.joined(separator: ","))
    }

    /// Response is lines of `v_sh600519="1~贵州茅台~600519~1212.00~...";`
    /// fields split by "~": [1]=name [3]=price [31]=change [32]=change%.
    static func parse(text: String, order: [String]) -> [Row] {
        var bySymbol: [String: Row] = [:]
        for line in text.split(whereSeparator: { $0.isNewline }) {
            guard let eq = line.firstIndex(of: "="), line.hasPrefix("v_") else { continue }
            let symbol = String(line[line.index(line.startIndex, offsetBy: 2)..<eq]).lowercased()
            let f = line[line.index(after: eq)...]
                .trimmingCharacters(in: CharacterSet(charactersIn: "\";"))
                .components(separatedBy: "~")
            guard f.count > 32 else { continue }
            let rawPrice = f[3].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let price = Double(rawPrice), price.isFinite,
                  let chg = Double(f[31]), chg.isFinite,
                  let pct = Double(f[32]), pct.isFinite else { continue }
            // lowercase key so the case-normalized query symbol still matches
            bySymbol[symbol.lowercased()] = Row(
                symbol: normalize(symbol),
                code: displayCode(symbol),
                name: f[1],
                price: rawPrice,
                pct: String(format: "%+.2f%%", pct),
                up: chg > 0 ? 1 : (chg < 0 ? -1 : 0))
        }
        return order.compactMap { bySymbol[$0.lowercased()] }
    }

    /// "sh600519" -> "600519", "usAAPL" -> "AAPL", "hk00700" -> "00700"
    static func displayCode(_ symbol: String) -> String {
        for p in ["sh", "sz", "bj", "hk", "us"] where symbol.hasPrefix(p) && symbol.count > 2 {
            return String(symbol.dropFirst(2)).uppercased()
        }
        return symbol.uppercased()
    }
}
