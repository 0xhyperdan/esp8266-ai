import AppKit
import Foundation
import XCTest
@testable import AIClockBridge

final class StockPollingTests: XCTestCase {
    func testBridgeResourcesShipTogether() {
        let resources = Bundle.aiClockResources
        XCTAssertNotNil(resources.url(forResource: "StockMarketDays", withExtension: "json"), resources.bundlePath)
        XCTAssertNotNil(resources.url(forResource: "NowPlayingProbe", withExtension: "swift",
                                      subdirectory: "SupportScripts"), resources.bundlePath)
    }

    private func date(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    func testMainlandSessionsAndWeekendShareTheCorrectSnapshot() {
        let market = StockMarket(symbol: "sz000001")
        let morning = date("2026-11-27T09:29:00+08:00")
        let afternoon = date("2026-11-27T12:59:00+08:00")
        let close = date("2026-11-27T15:00:00+08:00")

        let before = market.window(at: morning.addingTimeInterval(-1))
        XCTAssertEqual(before.phase, .snapshot(date("2026-11-26T15:00:00+08:00")))
        XCTAssertEqual(before.until, morning)
        for preopen in [morning, afternoon] {
            for second in [0, 37, 59] {
                let window = market.window(at: preopen.addingTimeInterval(Double(second)))
                XCTAssertEqual(window.phase, .snapshot(preopen))
                XCTAssertEqual(window.until, preopen.addingTimeInterval(60))
            }
            XCTAssertEqual(market.window(at: preopen.addingTimeInterval(60)).phase, .open)
        }
        let lunch = date("2026-11-27T11:30:00+08:00")
        XCTAssertEqual(market.window(at: lunch.addingTimeInterval(-1)).until, lunch)
        XCTAssertEqual(market.window(at: lunch).phase, .snapshot(lunch))
        XCTAssertEqual(market.window(at: afternoon.addingTimeInterval(-1)).phase, .snapshot(lunch))
        XCTAssertEqual(market.window(at: lunch).until, afternoon)
        XCTAssertEqual(market.window(at: close.addingTimeInterval(-1)).phase, .open)
        for instant in [close, date("2026-11-29T11:00:00+08:00")] {
            let window = market.window(at: instant)
            XCTAssertEqual(window.phase, .snapshot(close))
            XCTAssertEqual(window.until, date("2026-11-30T09:29:00+08:00"))
        }
    }

    func testHolidaysHalfDaysAndExchangeTimeZones() {
        let nationalDay = StockMarket.mainland.window(at: date("2026-10-02T10:00:00+08:00"))
        XCTAssertEqual(nationalDay.phase, .snapshot(date("2026-09-30T15:00:00+08:00")))
        XCTAssertEqual(nationalDay.until, date("2026-10-08T09:29:00+08:00"))

        let hkHalfDay = StockMarket(symbol: "hk00700").window(at: date("2026-12-24T12:00:00+08:00"))
        XCTAssertEqual(hkHalfDay.phase, .pause)
        let hkLunch = date("2026-12-01T12:00:00+08:00")
        XCTAssertEqual(StockMarket.hongKong.window(at: hkLunch).phase, .snapshot(hkLunch))
        XCTAssertEqual(hkHalfDay.until, date("2026-12-24T12:10:00+08:00"))
        let hkClose = StockMarket.hongKong.window(at: hkHalfDay.until)
        XCTAssertEqual(hkClose.phase, .snapshot(hkHalfDay.until))
        XCTAssertEqual(hkClose.until, date("2026-12-28T09:29:00+08:00"))

        let us = StockMarket(symbol: "usAAPL")
        XCTAssertEqual(us.window(at: date("2026-07-06T13:30:00Z")).phase, .open)
        let thanksgiving = us.window(at: date("2026-11-26T16:00:00Z"))
        XCTAssertEqual(thanksgiving.phase, .snapshot(date("2026-11-25T21:00:00Z")))
        XCTAssertEqual(thanksgiving.until, date("2026-11-27T14:29:00Z"))
        let halfDay = us.window(at: date("2026-11-27T14:30:00Z"))
        XCTAssertEqual(halfDay.phase, .open)
        XCTAssertEqual(halfDay.until, date("2026-11-27T18:00:00Z"))
        XCTAssertEqual(us.window(at: halfDay.until).phase, .snapshot(halfDay.until))
    }

    func testPollingMixedMarketsAcrossOpenCloseAndRestart() throws {
        let suite = "StockPollingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let watchlist = ["sh000001", "sz000001", "usAAPL"]
        defaults.set(watchlist.joined(separator: ","), forKey: StockMonitor.symbolsKey)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuoteRequest.self]
        let session = URLSession(configuration: config)
        var now = date("2026-11-27T09:29:59+08:00")
        var requests: [QuoteRequest] = []
        QuoteRequest.started = { requests.append($0) }
        var monitor = StockMonitor(defaults: defaults, session: session, now: { now })
        defer {
            monitor.stop()
            session.invalidateAndCancel()
            QuoteRequest.started = nil
            defaults.removePersistentDomain(forName: suite)
        }

        func receive(_ index: Int, symbols: [String]) throws -> QuoteRequest {
            XCTAssertTrue(waitUntil { requests.count > index })
            let request = try XCTUnwrap(requests.dropFirst(index).first)
            XCTAssertEqual(request.symbols, symbols)
            return request
        }

        monitor.start()
        let preopen = try receive(0, symbols: watchlist)
        preopen.finish(price: "10")
        XCTAssertTrue(waitUntil { monitor.snapshot.count == 3 })

        now = date("2026-11-27T09:30:00+08:00")
        let live = try receive(1, symbols: ["sh000001", "sz000001"])
        // Keep the request in flight across another actual one-second timer firing.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.15))
        XCTAssertEqual(requests.count, 2)
        live.finish(price: "11")
        XCTAssertTrue(waitUntil { monitor.snapshot.map(\.price) == ["11", "11", "10"] })
        let nextLive = try receive(2, symbols: ["sh000001", "sz000001"])
        now = date("2026-11-27T15:00:00+08:00")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.1))
        XCTAssertEqual(requests.count, 3)
        nextLive.finish(price: "12")
        XCTAssertTrue(waitUntil { monitor.snapshot.map(\.price) == ["12", "12", "10"] })

        let closing = try receive(3, symbols: ["sh000001", "sz000001"])
        closing.finish(price: "13")
        XCTAssertTrue(waitUntil { monitor.snapshot.map(\.price) == ["13", "13", "10"] })

        monitor.stop()
        now = date("2026-11-27T19:30:00+08:00")
        monitor = StockMonitor(defaults: defaults, session: session, now: { now })
        monitor.start()
        XCTAssertEqual(monitor.snapshot.map(\.price), ["13", "13", "10"])
        monitor.updateSymbols(["sz000001", "usAAPL", "sh600519"])
        let added = try receive(4, symbols: ["sh600519"])
        added.finish(price: "14")
        XCTAssertTrue(waitUntil { monitor.snapshot.map(\.price) == ["13", "10", "14"] })
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.1))
        XCTAssertEqual(requests.count, 5)
    }

    func testHoldingsShareRequestsAndPersistWithoutChangingTheWatchlist() throws {
        let suite = "PortfolioPolling.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("sh600519", forKey: StockMonitor.symbolsKey)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuoteRequest.self]
        let session = URLSession(configuration: configuration)
        let close = date("2026-12-01T15:00:02+08:00")
        var now = close
        var monitor = StockMonitor(defaults: defaults, session: session, now: { now })
        var requests: [QuoteRequest] = []
        QuoteRequest.started = { requests.append($0) }
        defer {
            monitor.stop()
            session.invalidateAndCancel()
            QuoteRequest.started = nil
            defaults.removePersistentDomain(forName: suite)
        }
        let positions = try PortfolioHolding.validate([
            .init(symbol: "sh600519", cost: "9.5", quantity: "100"),
            .init(symbol: "sz000001", cost: "12", quantity: "10")
        ])
        try monitor.updateHoldings(positions)
        monitor.start()
        XCTAssertTrue(waitUntil { requests.count == 1 })
        XCTAssertEqual(requests[0].symbols, ["sh600519", "sz000001"])
        requests[0].finish(price: "10")
        XCTAssertTrue(waitUntil { monitor.portfolioPage(at: now).pnl == "+30.00" })
        XCTAssertEqual(monitor.snapshot.map(\.symbol), ["sh600519"])
        let publicQuotes = try XCTUnwrap(JSONSerialization.jsonObject(with: monitor.jsonData()) as? [String: Any])
        XCTAssertEqual((publicQuotes["stocks"] as? [[String: Any]])?.count, 1)
        let frame = try JSONDecoder().decode(PortfolioPage.self, from: monitor.portfolioData(at: now))
        XCTAssertEqual(frame.state, .snapshot)
        XCTAssertEqual(frame.cost, "1070.00")
        monitor.stop()

        monitor = StockMonitor(defaults: defaults, session: session, now: { now })
        monitor.configureSources(watchlist: false, portfolio: true)
        monitor.start()
        XCTAssertEqual(monitor.holdings, positions)
        XCTAssertEqual(monitor.portfolioPage(at: close), frame)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(requests.count, 1)
        now = date("2026-12-02T10:00:00+08:00")
        monitor.stop()
        monitor.start()
        XCTAssertEqual(monitor.portfolioPage(at: now).state, .stale)
        XCTAssertTrue(waitUntil { requests.count == 2 })
        requests[1].finish(price: "11")
        XCTAssertTrue(waitUntil { monitor.portfolioPage(at: now).pnl == "+140.00" })
        try monitor.updateHoldings([])
        XCTAssertEqual(monitor.portfolioPage(at: now), .empty)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.1))
        XCTAssertEqual(requests.count, 2)
    }

    func testLunchRestoresOldPricesAndPersistsOnlySuccessfulSnapshots() throws {
        let suite = "LunchSnapshot.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let symbols = ["sh600519", "sz000001"]
        defaults.set(symbols.joined(separator: ","), forKey: StockMonitor.symbolsKey)
        defaults.set(["sh600519": "贵州茅台", "sz000001": "平安银行"], forKey: "stock_portfolio_company_names_v1")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuoteRequest.self]
        let session = URLSession(configuration: config)
        var now = date("2026-12-01T09:35:00+08:00")
        var monitor = StockMonitor(defaults: defaults, session: session, now: { now })
        var requests: [QuoteRequest] = []
        QuoteRequest.started = { requests.append($0) }
        defer {
            monitor.stop()
            session.invalidateAndCancel()
            QuoteRequest.started = nil
            defaults.removePersistentDomain(forName: suite)
        }
        func receive(_ number: Int, for expected: [String]) throws -> QuoteRequest {
            XCTAssertTrue(waitUntil { requests.count > number })
            let request = try XCTUnwrap(requests.dropFirst(number).first)
            XCTAssertEqual(request.symbols, expected)
            return request
        }
        func restart() {
            monitor.stop()
            monitor = StockMonitor(defaults: defaults, session: session, now: { now })
            monitor.start()
        }
        try monitor.updateHoldings(PortfolioHolding.validate(symbols.map {
            .init(symbol: $0, cost: "10", quantity: "100")
        }))
        monitor.start()
        try receive(0, for: symbols).finish(price: "9")
        XCTAssertTrue(waitUntil { monitor.portfolioPage(at: now).pnl == "-200.00" })

        now = date("2026-12-01T12:10:00+08:00")
        restart()
        XCTAssertEqual(monitor.portfolioPage(at: now).state, .stale)
        try receive(1, for: symbols).finish(price: "11", for: [symbols[0]])
        XCTAssertTrue(waitUntil { monitor.snapshot.map(\.price) == ["11", "9"] })
        XCTAssertEqual(monitor.portfolioPage(at: now).state, .stale)
        restart()
        try receive(2, for: [symbols[1]]).finish(price: "12")
        XCTAssertTrue(waitUntil { monitor.portfolioPage(at: now).pnl == "+300.00" })
        XCTAssertEqual(monitor.portfolioPage(at: now).state, .snapshot)

        restart()
        XCTAssertEqual(monitor.portfolioPage(at: now).pnl, "+300.00")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.1))
        XCTAssertEqual(requests.count, 3)
        now = date("2026-12-01T12:59:00+08:00")
        restart()
        try receive(3, for: symbols).finish(price: "12")
        XCTAssertTrue(waitUntil { monitor.portfolioPage(at: now).pnl == "+400.00" })
    }

    func testCompanyNamesReachTheOfflineAccountWhenLunchPricesAreUnavailable() throws {
        let suite = "PortfolioNames.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuoteRequest.self]
        let session = URLSession(configuration: config)
        let lunch = date("2026-12-01T12:10:00+08:00")
        var monitor = StockMonitor(defaults: defaults, session: session, now: { lunch })
        var requests: [QuoteRequest] = []
        QuoteRequest.started = { requests.append($0) }
        defer {
            monitor.stop()
            session.invalidateAndCancel()
            QuoteRequest.started = nil
            defaults.removePersistentDomain(forName: suite)
        }
        let holdings = try PortfolioHolding.validate([
            .init(symbol: "sz002241", cost: "10", quantity: "100"),
            .init(symbol: "sh601888", cost: "12", quantity: "100")
        ])
        try monitor.updateHoldings(holdings)
        monitor.configureSources(watchlist: false, portfolio: true)
        monitor.start()
        var editorResult: String?
        monitor.resolveCompanyName(for: "SZ002241") { editorResult = $0 }
        XCTAssertTrue(waitUntil { requests.count == 3 })
        for request in requests {
            let url = try XCTUnwrap(request.request.url)
            if url.host == "qt.gtimg.cn" {
                XCTAssertEqual(request.symbols, holdings.map(\.symbol))
                request.finish(body: "")
                continue
            }
            XCTAssertEqual(url.host, "smartbox.gtimg.cn")
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value
            request.finish(body: query == "002241"
                ? #"v_hint="sh~002241~错误名称~x~GP^sz~002241~\u6b4c\u5c14\u80a1\u4efd~g~GP-A""#
                : #"v_hint="sh~601888~中国中免~z~GP-A""#)
        }
        XCTAssertTrue(waitUntil { editorResult == "歌尔股份" && monitor.companyName(for: "sh601888") == "中国中免" })
        let frameData = monitor.portfolioData(at: lunch)
        let page = try JSONDecoder().decode(PortfolioPage.self, from: frameData)
        XCTAssertEqual(page.state, .waiting)
        XCTAssertEqual(page.pnl, "--")
        XCTAssertEqual(page.rows.map(\.code), ["002241", "601888"])
        XCTAssertEqual(page.rows.compactMap(\.name), ["歌尔股份", "中国中免"])
        for row in page.rows {
            let pixels = try XCTUnwrap(row.nameBitmap)
            XCTAssertEqual(pixels.count, 128)
            XCTAssertTrue(pixels.contains(where: { $0 != 0 }))
        }
        XCTAssertNotEqual(page.rows[0].nameBitmap, page.rows[1].nameBitmap)
        XCTAssertLessThan(frameData.count + "#PORTFOLIO \n".utf8.count, 2059)
        monitor.stop()
        monitor = StockMonitor(defaults: defaults, session: session, now: { lunch })
        monitor.configureSources(watchlist: false, portfolio: true)
        monitor.start()
        XCTAssertEqual(monitor.portfolioPage(at: lunch), page)
        XCTAssertTrue(waitUntil { requests.count == 4 })
        let retry = try XCTUnwrap(requests.last)
        XCTAssertEqual(retry.request.url?.host, "qt.gtimg.cn")
        XCTAssertEqual(retry.symbols, holdings.map(\.symbol))
        retry.finish(body: "")
    }

    func testDirectoryMatchesTheExchangeAndFullTicker() {
        let result = Data(#"v_hint="us~aapl.oq~苹果~p~GP^us~brk.b.n~伯克希尔B~b~GP^hk~00700~腾讯控股~t~GP""#.utf8)
        XCTAssertEqual(StockMonitor.directoryName(in: result, for: "usAAPL"), "苹果")
        XCTAssertEqual(StockMonitor.directoryName(in: result, for: "usBRK.B"), "伯克希尔B")
        XCTAssertEqual(StockMonitor.directoryName(in: result, for: "hk00700"), "腾讯控股")
        XCTAssertNil(StockMonitor.directoryName(in: result, for: "usBRK"))
        XCTAssertNil(StockMonitor.directoryName(in: result, for: "us00700"))
        XCTAssertNil(StockMonitor.directoryName(in: Data("not a company".utf8), for: "usAAPL"))
    }

    func testStockPickerKeepsTheSelectedExchangeAndNeverSavesAnAmbiguousQuery() throws {
        let suite = "StockPicker.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(["sz002241": "歌尔股份"], forKey: "stock_portfolio_company_names_v1")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuoteRequest.self]
        let session = URLSession(configuration: config)
        let monitor = StockMonitor(defaults: defaults, session: session)
        let original = try PortfolioHolding.validate([.init(symbol: "sz002241", cost: "12", quantity: "30")])
        try monitor.updateHoldings(original)
        let controller = PortfolioWindowController(monitor: monitor)
        let window = try XCTUnwrap(controller.window)
        defer {
            window.orderOut(nil)
            session.invalidateAndCancel()
            QuoteRequest.started = nil
            defaults.removePersistentDomain(forName: suite)
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        controller.loadSavedHoldings()
        window.orderBack(nil)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let save = try XCTUnwrap(descendants(content).compactMap { $0 as? NSButton }.first { $0.title == "保存持仓" })
        func field() throws -> PortfolioStockField {
            try XCTUnwrap(descendants(content).compactMap { $0 as? PortfolioStockField }.first)
        }
        func enter(_ text: String) throws -> NSTextView {
            let stock = try field()
            XCTAssertTrue(window.makeFirstResponder(stock))
            let editor = try XCTUnwrap(stock.currentEditor() as? NSTextView)
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            return editor
        }
        func table() -> NSTableView? {
            window.childWindows?.compactMap(\.contentView).flatMap(descendants).compactMap { $0 as? NSTableView }.first
        }
        var queries: [String] = []
        QuoteRequest.started = { request in
            let term = URLComponents(url: request.request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "q" }?.value ?? ""
            queries.append(term)
            switch term {
            case "中免":
                request.finish(body: #"v_hint="hk~17178~中免购A~z~QZ^sh~601888~中国中免~z~GP-A^hk~01880~中国中免~z~GP""#)
            case "000001":
                request.finish(body: #"v_hint="sh~000001~上证指数~s~ZS^sz~000001~平安银行~p~GP-A""#)
            case "002241": request.finish(body: #"v_hint="sz~002241~歌尔股份~g~GP-A""#)
            default: request.finish(body: #"v_hint="N""#)
            }
        }
        XCTAssertEqual(try field().stringValue, "歌尔股份")
        let editor = try enter("中免")
        XCTAssertTrue(waitUntil { table()?.numberOfRows == 3 })
        XCTAssertEqual(editor.string, "中免")
        save.performClick(nil)
        XCTAssertEqual(monitor.holdings, original)
        let stock = try field()
        for _ in 0..<2 { XCTAssertTrue(stock.control(stock, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:)))) }
        XCTAssertTrue(stock.control(stock, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(editor.string, "中国中免")
        XCTAssertTrue(stock.toolTip?.contains("hk01880") == true)
        save.performClick(nil)
        XCTAssertEqual(monitor.holdings.first?.symbol, "hk01880")
        XCTAssertEqual(monitor.holdings.first?.currency, .hkd)
        let ambiguous = try enter("000001")
        XCTAssertTrue(waitUntil { table()?.numberOfRows == 2 })
        XCTAssertEqual(ambiguous.string, "000001")
        save.performClick(nil)
        XCTAssertEqual(monitor.holdings.first?.symbol, "hk01880")
        let exact = try enter("002241")
        XCTAssertTrue(waitUntil { exact.string == "歌尔股份" })
        save.performClick(nil)
        XCTAssertEqual(monitor.holdings, original)
        XCTAssertEqual(queries.filter { $0 == "中免" }.count, 1)
    }

    func testStockPickerIgnoresOldSearchesAndWaitsForMarkedText() throws {
        let suite = "PickerComposition.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuoteRequest.self]
        let session = URLSession(configuration: config)
        let monitor = StockMonitor(defaults: defaults, session: session)
        let field = PortfolioStockField(symbol: nil, monitor: monitor)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 85),
                              styleMask: [.titled], backing: .buffered, defer: false)
        field.frame = NSRect(x: 10, y: 36, width: 170, height: 24)
        window.contentView?.addSubview(field)
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            session.invalidateAndCancel()
            QuoteRequest.started = nil
            defaults.removePersistentDomain(forName: suite)
        }
        var requests: [QuoteRequest] = []
        QuoteRequest.started = { requests.append($0) }
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.setMarkedText("ge", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: 0, length: 0))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.45))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertTrue(requests.isEmpty)
        editor.insertText("002241", replacementRange: editor.markedRange())
        XCTAssertTrue(waitUntil { requests.count == 1 })
        requests[0].finish(body: #"v_hint="sz~002241~歌尔股份~gegf~GP-A""#)
        editor.insertText("601888", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(waitUntil { requests.count == 2 })
        XCTAssertEqual(editor.string, "601888")
        requests[1].finish(body: #"v_hint="sh~601888~中国中免~zgzm~GP-A""#)
        XCTAssertTrue(waitUntil { editor.string == "中国中免" })
        XCTAssertEqual(try field.symbolForSaving(row: 0, retry: false, afterMatching: {}), "sh601888")
    }

    func testBareTickerNeedsDirectoryConfirmationEvenWithCachedHoldings() {
        let bank = StockSecurity(symbol: "sz000001", name: "平安银行")
        let index = StockSecurity(symbol: "sh000001", name: "上证指数")
        XCTAssertNil(StockSearchResults(query: "000001", directory: [], cached: [bank]).exactCode)
        XCTAssertNil(StockSearchResults(query: "000001", directory: nil, cached: [bank]).exactCode)
        XCTAssertNil(StockSearchResults(query: "000001", directory: [index], cached: [bank]).exactCode)
        XCTAssertEqual(StockSearchResults(query: "sz000001", directory: nil, cached: [bank]).exactCode, bank)
        let usBank = StockSecurity(symbol: "usUSB", name: "美国合众银行")
        XCTAssertEqual(StockSearchResults(query: "USB", directory: [usBank], cached: []).exactCode, usBank)
        XCTAssertEqual(StockSearchResults(query: "usb", directory: [usBank], cached: []).exactCode, usBank)
        let preferred = Data(#"v_hint="us~usb-a.n~Series A~usb~GP""#.utf8)
        XCTAssertEqual(StockSecurity.directoryResults(in: preferred)?.first?.symbol, "usUSB-A")
    }

    private func waitUntil(_ predicate: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: 3)
        while !predicate() && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        return predicate()
    }
}

// Test transport for the real URLSession/timer path. Requests finish when the test supplies a reply.
private final class QuoteRequest: URLProtocol {
    static var started: ((QuoteRequest) -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { DispatchQueue.main.async { Self.started?(self) } }
    override func stopLoading() {}

    var symbols: [String] {
        String(request.url!.path.dropFirst("/q=".count)).components(separatedBy: ",")
    }

    func finish(price: String, for returnedSymbols: [String]? = nil) {
        let body = (returnedSymbols ?? symbols).map { symbol in
            var fields = Array(repeating: "0", count: 33)
            fields[1] = symbol
            fields[3] = price
            return "v_\(symbol)=\"\(fields.joined(separator: "~"))\";"
        }.joined(separator: "\n")
        finish(body: body)
    }

    func finish(body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
