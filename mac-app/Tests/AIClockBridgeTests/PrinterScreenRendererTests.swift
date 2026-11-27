import XCTest
@testable import AIClockBridge

final class PrinterScreenRendererTests: XCTestCase {
    private static func runningStatus() -> PrinterStatus {
        var status = PrinterStatus()
        status.supported = true
        status.configured = true
        status.enabled = true
        status.connected = true
        status.state = "RUNNING"
        status.job = "benchy.gcode"
        status.progress = 34
        status.remainingMinutes = 45
        status.layer = 8
        status.totalLayers = 100
        status.nozzle = 220
        status.bed = 60
        return status
    }

    /// True when any pixel in rows y0..<y1 of the big-endian RGB565 frame is
    /// non-black.
    private static func bandHasInk(_ frame: Data, _ y0: Int, _ y1: Int) -> Bool {
        let width = 240
        let bytes = [UInt8](frame)
        for y in y0..<y1 {
            let rowStart = y * width * 2
            for x in 0..<width {
                let offset = rowStart + x * 2
                if bytes[offset] != 0 || bytes[offset + 1] != 0 { return true }
            }
        }
        return false
    }

    func testFrameIsDeviceSizedAndOrientedForTopLeftBlit() throws {
        let renderer = PrinterScreenRenderer(statusProvider: { Self.runningStatus() })
        let frame = renderer.screenRGB565()

        XCTAssertEqual(frame.count, 240 * 240 * 2)
        // PrinterScene draws "BAMBU" 10pt from the top and never paints the
        // top or bottom margins. A flipped render would push the title into
        // the bottom band instead.
        XCTAssertTrue(Self.bandHasInk(frame, 10, 40), "title should paint near the top")
        XCTAssertFalse(Self.bandHasInk(frame, 0, 10), "nothing should paint above the title")
        XCTAssertFalse(Self.bandHasInk(frame, 230, 240), "flipped render would paint here")
    }

    func testUnconfiguredPrinterProducesNoFrame() {
        var status = PrinterStatus()
        status.supported = true
        let renderer = PrinterScreenRenderer(statusProvider: { status })

        XCTAssertEqual(renderer.screenRGB565().count, 0)
        XCTAssertNil(renderer.wiredScreenSnapshot())

        let envelope = try? JSONSerialization.jsonObject(
            with: renderer.envelopeJSON()
        ) as? [String: Any]
        XCTAssertEqual(envelope?["screen_rev"] as? Int, -1)
    }

    func testEnvelopeInjectsScreenRevAndKeepsPrinterFields() throws {
        let renderer = PrinterScreenRenderer(statusProvider: { Self.runningStatus() })
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: renderer.envelopeJSON()) as? [String: Any]
        )

        XCTAssertEqual(object["state"] as? String, "RUNNING")
        XCTAssertEqual(object["progress"] as? Int, 34)
        XCTAssertGreaterThanOrEqual(object["screen_rev"] as? Int ?? -1, 0)
    }

    func testStatusChangeBumpsRevision() throws {
        var status = Self.runningStatus()
        let renderer = PrinterScreenRenderer(statusProvider: { status })
        let first = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: renderer.envelopeJSON()) as? [String: Any]
        )
        let firstRev = try XCTUnwrap(first["screen_rev"] as? Int)

        status.progress = 50
        let second = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: renderer.envelopeJSON()) as? [String: Any]
        )
        XCTAssertNotEqual(second["screen_rev"] as? Int, firstRev)

        // Identical content must not re-render: revision stays put.
        let third = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: renderer.envelopeJSON()) as? [String: Any]
        )
        XCTAssertEqual(third["screen_rev"] as? Int, second["screen_rev"] as? Int)
    }

    func testInjectScreenRevPreservesMalformedInput() throws {
        let envelope = Data("not json".utf8)
        XCTAssertEqual(PrinterScreenRenderer.injectScreenRev(envelope, rev: 3), envelope)
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(
                with: PrinterScreenRenderer.injectScreenRev(Data("{}".utf8), rev: 3)
            ) as? [String: Any]
        )
        XCTAssertEqual(object["screen_rev"] as? Int, 3)
    }
}
