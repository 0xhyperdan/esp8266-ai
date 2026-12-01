import AppKit
import XCTest
@testable import AIClockBridge

final class PortfolioTests: XCTestCase {
    private let open = ISO8601DateFormatter().date(from: "2026-12-01T10:00:00+08:00")!

    private func quote(_ symbol: String, _ price: String, at date: Date? = nil) -> StockMonitor.Row {
        .init(symbol: symbol, code: StockMonitor.displayCode(symbol), name: "", price: price,
              pct: "+9.00%", up: 1, receivedAt: date ?? open)
    }

    func testPerCurrencyTotalsAndEveryHoldingIsReachable() throws {
        let positions = try PortfolioHolding.validate([
            .init(symbol: "sh600519", cost: "10", quantity: "100"),
            .init(symbol: "sz000001", cost: "20", quantity: "50"),
            .init(symbol: "bj920001", cost: "3.1", quantity: "2.5"),
            .init(symbol: "HK700", cost: "12.40", quantity: "100"),
            .init(symbol: "usbrk.b", cost: "20", quantity: "0.75")
        ])
        let quotes = [quote("sh600519", "12"), quote("sz000001", "19"), quote("bj920001", "3.5"),
                      quote("hk00700", "12"), quote("usBRK.B", "22")]
        let bySymbol = Dictionary(uniqueKeysWithValues: quotes.map { ($0.symbol, $0) })
        func page(_ elapsed: Double) -> PortfolioPage {
            PortfolioValuation.page(holdings: positions, quotes: bySymbol, at: open, elapsed: elapsed)
        }
        let cny = page(0)
        XCTAssertEqual(cny.state, .live)
        XCTAssertEqual(cny.pages, 4)
        XCTAssertEqual(cny.currency, "CNY")
        XCTAssertEqual(cny.cost, "2007.75")
        XCTAssertEqual(cny.value, "2158.75")
        XCTAssertEqual(cny.pnl, "+151.00")
        XCTAssertEqual(cny.pct, "+7.52%")
        XCTAssertEqual(cny.rows.map(\.pnl), ["+200.00", "-50.00"])
        XCTAssertEqual(cny.rows.map(\.dir), [1, -1])
        XCTAssertEqual(cny.rows.map(\.market), ["SH", "SZ"])
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(cny)) as? [String: Any])
        var legacyRows = try XCTUnwrap(legacy["rows"] as? [[String: Any]])
        for index in legacyRows.indices { legacyRows[index].removeValue(forKey: "market") }
        legacy["rows"] = legacyRows
        let decoded = try JSONDecoder().decode(PortfolioPage.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded.rows.map(\.code), cny.rows.map(\.code))
        XCTAssertNil(decoded.rows.first?.market)
        XCTAssertEqual(page(8).rows.map(\.code), ["920001"])
        XCTAssertEqual(page(8).pnl, cny.pnl)
        XCTAssertEqual(page(16).currency, "HKD")
        XCTAssertEqual(page(16).pnl, "-40.00")
        XCTAssertEqual(page(24).currency, "USD")
        XCTAssertEqual(page(24).pnl, "+1.50")
        XCTAssertEqual(page(32), cny)
        XCTAssertLessThan(try JSONEncoder().encode(cny).count, 1024)
    }

    func testIncompleteZeroCostAndStaleQuotes() throws {
        let positions = try PortfolioHolding.validate([
            .init(symbol: "sh600519", cost: "0", quantity: "50"),
            .init(symbol: "sz000001", cost: "5.125", quantity: "0.8")
        ])
        let first = quote("sh600519", "5")
        let partial = PortfolioValuation.page(holdings: positions,
            quotes: [first.symbol: first, "sz000001": quote("sz000001", "0")], at: open, elapsed: 0)
        XCTAssertEqual(partial.state, .waiting)
        XCTAssertEqual(partial.cost, "4.10")
        XCTAssertEqual([partial.value, partial.pnl, partial.pct], ["--", "--", "--"])
        XCTAssertEqual(partial.rows.map(\.pnl), ["+250.00", "--"])
        XCTAssertEqual(partial.rows[0].pct, "--")
        let old = PortfolioValuation.page(holdings: [positions[0]], quotes: [first.symbol: first],
                                          at: open.addingTimeInterval(11), elapsed: 0)
        XCTAssertEqual(old.state, .stale)
        XCTAssertEqual(old.pnl, "+250.00")
        let lunch = ISO8601DateFormatter().date(from: "2026-12-01T12:10:00+08:00")!
        XCTAssertEqual(PortfolioValuation.page(holdings: [positions[0]], quotes: [first.symbol: first],
                                              at: lunch, elapsed: 0).state, .stale)
        let lastTrade = ISO8601DateFormatter().date(from: "2026-12-01T11:29:59+08:00")!
        XCTAssertEqual(PortfolioValuation.page(holdings: [positions[0]],
            quotes: [first.symbol: quote(first.symbol, "5", at: lastTrade)], at: lunch, elapsed: 0).state, .stale)
        let morningClose = lastTrade.addingTimeInterval(1)
        XCTAssertEqual(PortfolioValuation.page(holdings: [positions[0]],
            quotes: [first.symbol: quote(first.symbol, "5", at: morningClose)], at: lunch, elapsed: 0).state, .snapshot)
        let close = ISO8601DateFormatter().date(from: "2026-12-01T15:00:00+08:00")!
        let end = PortfolioValuation.page(holdings: [positions[0]],
            quotes: [first.symbol: quote(first.symbol, "5", at: close)], at: close, elapsed: 0)
        XCTAssertEqual(end.state, .snapshot)
        XCTAssertEqual(PortfolioValuation.page(holdings: [], quotes: [:], at: open, elapsed: 0), .empty)
    }

    func testInputMustBeCompleteAndDuplicateCodesAreNormalized() throws {
        typealias Input = PortfolioHolding.Input
        XCTAssertTrue(try PortfolioHolding.validate([Input()]).isEmpty)
        let normalized = try PortfolioHolding.validate([
            Input(symbol: " HK700 ", cost: "4.12345678", quantity: "0.001", currency: .usd)
        ])
        XCTAssertEqual(normalized.first?.symbol, "hk00700")
        XCTAssertEqual(normalized.first?.currency, .usd)
        for row in [Input(symbol: "shABC", cost: "1", quantity: "1"),
                    Input(symbol: "usTEST", cost: "12oops", quantity: "1"),
                    Input(symbol: "usTEST", cost: "-1", quantity: "1"),
                    Input(symbol: "usTEST", cost: "1", quantity: "0"),
                    Input(symbol: "", cost: "1", quantity: "3")] {
            XCTAssertThrowsError(try PortfolioHolding.validate([row]))
        }
        XCTAssertThrowsError(try PortfolioHolding.validate([
            Input(symbol: "HK700", cost: "10", quantity: "1"),
            Input(symbol: "hk00700", cost: "20", quantity: "1")
        ]))
    }

    func testAccountEditorSavesAndRemovesPositionsThroughItsButtons() throws {
        _ = NSApplication.shared
        let suite = "PortfolioEditor.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["hk00700": "腾讯控股"], forKey: "stock_portfolio_company_names_v1")
        let monitor = StockMonitor(defaults: defaults)
        let controller = PortfolioWindowController(monitor: monitor)
        controller.loadSavedHoldings()
        let content = try XCTUnwrap(controller.window?.contentView)
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let views = descendants(content)
        let grid = try XCTUnwrap(views.compactMap { $0 as? NSGridView }.first)
        func codeField(_ index: Int) throws -> NSTextField {
            let cell = try XCTUnwrap(grid.cell(atColumnIndex: 0, rowIndex: index).contentView)
            return try XCTUnwrap(descendants(cell).compactMap { $0 as? NSTextField }.first {
                $0.accessibilityLabel() == "股票名称或代码"
            })
        }
        func checkRowControls(_ count: Int, file: StaticString = #filePath, line: UInt = #line) throws {
            content.layoutSubtreeIfNeeded()
            let attached = descendants(grid)
            XCTAssertEqual(attached.compactMap { $0 as? NSPopUpButton }.count, count, file: file, line: line)
            XCTAssertEqual(attached.compactMap { $0 as? NSButton }.filter { $0.toolTip == "移除此持仓" }.count,
                           count, file: file, line: line)
            for i in 1...count {
                let pop = try XCTUnwrap(grid.cell(atColumnIndex: 3, rowIndex: i).contentView as? NSPopUpButton)
                let remove = try XCTUnwrap(grid.cell(atColumnIndex: 4, rowIndex: i).contentView as? NSButton)
                let a = pop.convert(pop.bounds, to: grid), b = remove.convert(remove.bounds, to: grid)
                for column in 0...2 {
                    let field = try XCTUnwrap(grid.cell(atColumnIndex: column, rowIndex: i).contentView as? NSTextField)
                    XCTAssertEqual(field.convert(field.bounds, to: grid).midY, a.midY, accuracy: 1, file: file, line: line)
                }
                XCTAssertEqual(a.width, 76, accuracy: 0.5, file: file, line: line)
                XCTAssertEqual(b.width, 24, accuracy: 0.5, file: file, line: line)
                XCTAssertGreaterThanOrEqual(b.height, 24, file: file, line: line)
                XCTAssertEqual(a.midY, b.midY, accuracy: 1, file: file, line: line)
                XCTAssertGreaterThan(b.minX, a.maxX, file: file, line: line)
                XCTAssertEqual(remove.imagePosition, .imageOnly, file: file, line: line)
                XCTAssertEqual(remove.imageScaling, .scaleNone, file: file, line: line)
            }
        }
        func button(_ title: String) throws -> NSButton {
            try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == title })
        }
        let save = try button("保存持仓")
        let add = try button("添加持仓")
        add.performClick(nil)
        XCTAssertEqual(grid.numberOfRows, 3)
        content.layoutSubtreeIfNeeded()
        let preview = try XCTUnwrap(views.compactMap { $0 as? MirrorView }.first)
        XCTAssertEqual(preview.frame.size, NSSize(width: 240, height: 240))
        try checkRowControls(2)
        let code = try codeField(1)
        XCTAssertGreaterThan(code.frame.width, 80)
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(window.contentMinSize)
        content.layoutSubtreeIfNeeded()
        let smallWidth = code.frame.width
        window.setContentSize(NSSize(width: window.contentMinSize.width + 160, height: 360))
        content.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(code.frame.width, smallWidth + 140)
        try checkRowControls(2)
        code.stringValue = "hk700"
        code.delegate?.controlTextDidEndEditing?(Notification(name: NSControl.textDidEndEditingNotification, object: code))
        XCTAssertTrue(descendants(grid).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "腾讯控股" })
        (grid.cell(atColumnIndex: 1, rowIndex: 1).contentView as? NSTextField)?.stringValue = "12.50"
        let qty = try XCTUnwrap(grid.cell(atColumnIndex: 2, rowIndex: 1).contentView as? NSTextField)
        qty.stringValue = "0"
        save.performClick(nil)
        XCTAssertTrue(monitor.holdings.isEmpty)
        XCTAssertEqual(grid.numberOfRows, 3)
        qty.stringValue = "80"
        save.performClick(nil)
        XCTAssertEqual(monitor.holdings.map(\.symbol), ["hk00700"])
        XCTAssertEqual(monitor.portfolioPage(at: Date()).cost, "1000.00")
        XCTAssertEqual(grid.numberOfRows, 2)
        controller.loadSavedHoldings()
        try checkRowControls(1)
        XCTAssertEqual(try codeField(1).stringValue, "腾讯控股")
        XCTAssertTrue(try codeField(1).toolTip?.contains("hk00700") == true)
        let remove = try XCTUnwrap(grid.cell(atColumnIndex: 4, rowIndex: 1).contentView as? NSButton)
        remove.performClick(nil)
        save.performClick(nil)
        try checkRowControls(1)
        XCTAssertNil(remove.superview)
        XCTAssertTrue(StockMonitor(defaults: defaults).holdings.isEmpty)
        for _ in 0..<12 { add.performClick(nil) }
        content.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(grid.enclosingScrollView)
        let lastCode = try XCTUnwrap(grid.cell(atColumnIndex: 0, rowIndex: grid.numberOfRows - 1).contentView)
        lastCode.scrollToVisible(lastCode.bounds)
        XCTAssertGreaterThan(scroll.documentView!.bounds.height, scroll.contentView.bounds.height)
        XCTAssertTrue(lastCode.visibleRect.intersects(lastCode.bounds))
    }

    func testRenderedDashboardAtPanelSizeAndAnimation() throws {
        let holdings = try PortfolioHolding.validate([
            .init(symbol: "sz009981", cost: "24", quantity: "100"),
            .init(symbol: "sh609982", cost: "36", quantity: "80")
        ])
        var first = quote("sz009981", "25"), second = quote("sh609982", "35.50")
        first.previousClose = "25.80"
        second.previousClose = "35.20"
        first.quoteDay = 20261201
        second.quoteDay = 20261201
        let sample = PortfolioValuation.page(holdings: holdings,
            quotes: [first.symbol: first, second.symbol: second],
            companyNames: [first.symbol: "晨星科技", second.symbol: "远海制造"], at: open, elapsed: 0)
        XCTAssertEqual(sample.pnl, "+60.00")
        XCTAssertEqual(sample.dailyPnl, "-56.00")
        func render(_ page: PortfolioPage, time: Double, reduce: Bool = false) throws -> Data {
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 240, pixelsHigh: 240,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 960, bitsPerPixel: 32))
            let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep)).cgContext
            ctx.translateBy(x: 0, y: 240)
            ctx.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            PortfolioScene.draw(page, time: time, changedAt: 0, dailyChangedAt: 0, reduceMotion: reduce)
            NSGraphicsContext.restoreGraphicsState()
            XCTAssertEqual(rep.pixelsWide, 240)
            XCTAssertEqual(rep.pixelsHigh, 240)
            return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }
        func pixel565(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> UInt16 {
            var pixel = [Int](repeating: 0, count: rep.samplesPerPixel)
            rep.getPixel(&pixel, atX: x, y: y)
            return UInt16(pixel[0] >> 3) << 11 | UInt16(pixel[1] >> 2) << 5 | UInt16(pixel[2] >> 3)
        }
        let png = try render(sample, time: 0.25)
        let live = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(pixel565(live, 4, 4), 0x0000)
        XCTAssertEqual(pixel565(live, 13, 75), 0x0746)
        XCTAssertEqual(pixel565(live, 104, 15), 0xFE69)
        XCTAssertEqual(pixel565(live, 13, 196), 0xFA06)
        XCTAssertEqual(pixel565(live, 13, 222), 0x0746)
        let empty = try XCTUnwrap(NSBitmapImageRep(data: render(.empty, time: 0)))
        XCTAssertEqual(pixel565(empty, 25, 85), 0x0000)
        XCTAssertEqual(pixel565(empty, 104, 85), 0xFE69)
        XCTAssertNotEqual(png, try render(sample, time: 1.5))
        XCTAssertEqual(try render(sample, time: 0.25, reduce: true), try render(sample, time: 1.5, reduce: true))
        if let output = ProcessInfo.processInfo.environment["AICLOCK_PORTFOLIO_PREVIEW"] {
            try png.write(to: URL(fileURLWithPath: output))
        }
    }
}
