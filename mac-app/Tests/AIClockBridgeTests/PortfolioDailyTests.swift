import Foundation
import XCTest
@testable import AIClockBridge

final class PortfolioDailyTests: XCTestCase {
    private let open = ISO8601DateFormatter().date(from: "2026-12-01T10:05:00+08:00")!

    private func quote(_ symbol: String, price: String = "12", prior: String = "10",
                       stamp: String = "20261201100500", at received: Date? = nil,
                       name: String = "Fixture") throws -> StockMonitor.Row {
        var fields = Array(repeating: "", count: 33)
        fields[1] = name
        fields[2] = StockMonitor.displayCode(symbol)
        fields[3] = price
        fields[4] = prior
        fields[30] = stamp
        // A rounded change is insufficient for a precise portfolio calculation.
        fields[31] = "0"
        fields[32] = "0"
        let text = "v_\(symbol)=\"\(fields.joined(separator: "~"))\";"
        var result = try XCTUnwrap(StockMonitor.parse(text: text, order: [symbol]).first)
        result.receivedAt = received ?? open
        return result
    }

    private func page(_ inputs: [PortfolioHolding.Input], _ quotes: [StockMonitor.Row],
                      at date: Date, elapsed: TimeInterval = 0) throws -> PortfolioPage {
        let holdings = try PortfolioHolding.validate(inputs)
        let indexed = Dictionary(uniqueKeysWithValues: quotes.map { ($0.symbol, $0) })
        return PortfolioValuation.page(holdings: holdings, quotes: indexed, at: date, elapsed: elapsed)
    }

    func testAggregateUsesAllPagesAndPriorCloseValueWithDecimalShares() throws {
        let inputs: [PortfolioHolding.Input] = [
            .init(symbol: "sh999911", cost: "2", quantity: "1.5"),
            .init(symbol: "sz999912", cost: "9", quantity: "10"),
            .init(symbol: "bj999913", cost: "4", quantity: "4")
        ]
        let quotes = try [
            quote("sh999911", price: "2.125", prior: "2.625"),
            quote("sz999912", price: "10.125", prior: "10.100"),
            quote("bj999913", price: "3.40", prior: "3.00")
        ]
        let first = try page(inputs, quotes, at: open)
        let second = try page(inputs, quotes, at: open, elapsed: PortfolioValuation.pageDuration)
        for value in [first, second] {
            XCTAssertEqual(value.dailyPnl, "+1.10")
            XCTAssertEqual(value.dailyPct, "+0.94%")
            XCTAssertEqual(value.dailyDir, 1)
        }
        XCTAssertEqual(first.rows.map(\.dailyPnl), ["-0.75", "+0.25"])
        XCTAssertEqual(first.rows.map(\.dailyDir), [-1, 1])
        XCTAssertEqual(second.rows.map(\.dailyPnl), ["+1.60"])
    }

    func testMissingPriorOrLegacyReceiptPreservesCumulativeAndKnownRow() throws {
        let inputs: [PortfolioHolding.Input] = [
            .init(symbol: "sh999911", cost: "9", quantity: "2"),
            .init(symbol: "sz999912", cost: "11", quantity: "3")
        ]
        let legacyJSON = Data(#"{"symbol":"sz999912","code":"999912","name":"Fixture","price":"12","pct":"+1.00%","up":1}"#.utf8)
        let legacy = try JSONDecoder().decode(StockMonitor.Row.self, from: legacyJSON)
        XCTAssertNil(legacy.previousClose)
        XCTAssertNil(legacy.quoteDay)
        let good = try quote("sh999911")
        for incomplete in [legacy, try quote("sz999912", prior: "0"),
                           try quote("sz999912", prior: "NaN"), try quote("sz999912", stamp: "")] {
            let result = try page(inputs, [good, incomplete], at: open)
            XCTAssertEqual(result.pnl, "+9.00")
            XCTAssertEqual(result.dailyPnl ?? "--", "--")
            XCTAssertEqual(result.dailyPct ?? "--", "--")
            XCTAssertEqual(result.rows[0].dailyPnl, "+4.00")
            XCTAssertEqual(result.rows[1].dailyPnl ?? "--", "--")
        }
    }

    func testProviderDatesAcrossExchangesAndUSMidnightInChina() throws {
        for (symbol, stamp) in [("sh999911", "20261201100500"),
                                ("hk09991", "2026/12/01 10:05:00"),
                                ("usZZFIX", "2026-12-01 15:05:00")] {
            let row = try quote(symbol, prior: "9.875", stamp: stamp)
            XCTAssertEqual(row.quoteDay, 20261201, symbol)
            XCTAssertEqual(row.previousClose, "9.875", symbol)
        }
        let inNewYork = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-02T04:05:00+08:00"))
        let delayed = try quote("usZZFIX", stamp: "2026-12-01 15:00:00",
                                at: inNewYork.addingTimeInterval(-300))
        let result = try page([.init(symbol: "usZZFIX", cost: "9", quantity: "2")],
                              [delayed], at: inNewYork)
        XCTAssertEqual(result.state, .stale)
        XCTAssertEqual(result.dailyPnl, "+4.00")
    }

    func testFreshReceiptDoesNotRollYesterdayIntoPreopenOrAWeekend() throws {
        let cases = [
            ("2026-12-01T09:29:00+08:00", "20261130150000", false),
            ("2026-12-01T12:10:00+08:00", "20261201113000", true),
            ("2026-12-01T16:00:00+08:00", "20261201150000", true),
            ("2026-12-05T10:00:00+08:00", "20261204150000", false),
            ("2026-12-05T10:00:00+08:00", "20261205100000", false)
        ]
        for (nowText, stamp, show) in cases {
            let now = try XCTUnwrap(ISO8601DateFormatter().date(from: nowText))
            let row = try quote("sh999911", stamp: stamp, at: now)
            let result = try page([.init(symbol: "sh999911", cost: "9", quantity: "2")],
                                  [row], at: now)
            XCTAssertEqual(result.dailyPnl ?? "--", show ? "+4.00" : "--", nowText)
        }
    }

    func testTwoFullSizeNamesAndDailyFieldsFitOnTheDeviceWire() throws {
        let names = ["甲", "乙"].map { $0 + String(repeating: "\u{001F}", count: 47) }
        let codes = ["usZZA12345678901", "usZZB12345678901"]
        let stamp = "2026-12-01 10:05:00"
        let usOpen = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-01T10:05:00-05:00"))
        let inputs = codes.map { PortfolioHolding.Input(symbol: $0, cost: "9999.99", quantity: "99999") }
        let quotes = try zip(codes, names).map { symbol, name in
            try quote(symbol, price: "12345.125", prior: "12222.875", stamp: stamp,
                      at: usOpen, name: name)
        }
        let result = try page(inputs, quotes, at: usOpen)
        XCTAssertEqual(result.rows.count, 2)
        XCTAssertEqual(result.rows.compactMap { $0.nameBitmap?.count }, [128, 128])
        XCTAssertNotEqual(result.dailyPnl ?? "--", "--")
        let bytes = try JSONEncoder().encode(result)
        // The firmware stores the prefix and JSON in char[2059], then appends NUL.
        XCTAssertLessThanOrEqual(bytes.count, 2047)
        XCTAssertLessThanOrEqual("#PORTFOLIO ".utf8.count + bytes.count + 1, 2059)
        XCTAssertEqual(try JSONDecoder().decode(PortfolioPage.self, from: bytes), result)
    }
}
