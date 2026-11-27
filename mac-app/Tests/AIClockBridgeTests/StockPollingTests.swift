import Foundation
import XCTest
@testable import AIClockBridge

final class StockPollingTests: XCTestCase {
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
        XCTAssertEqual(market.window(at: lunch).phase, .pause)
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

    func finish(price: String) {
        let body = symbols.map { symbol in
            var fields = Array(repeating: "0", count: 33)
            fields[1] = symbol
            fields[3] = price
            return "v_\(symbol)=\"\(fields.joined(separator: "~"))\";"
        }.joined(separator: "\n")
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
