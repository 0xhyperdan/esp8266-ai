import AppKit
import Foundation

/// Renders the printer dashboard as a device-sized RGB565 frame so the
/// firmware can show the Chinese chrome on panels without a CJK font.
/// Reuses PrinterScene.draw so the device matches the menu bar preview.
final class PrinterScreenRenderer {
    private static let screenSize = 240

    private let statusProvider: () -> PrinterStatus
    private let lock = NSLock()
    private var renderedStatus: PrinterStatus?
    private var cachedRGB565 = Data()
    private var cachedRLE565 = Data()
    private var cachedScreenRevision = -1

    init(statusProvider: @escaping () -> PrinterStatus) {
        self.statusProvider = statusProvider
    }

    /// Raw frame for the WiFi route. Empty while the bridge has no printer
    /// configured, which makes HTTPServer answer 404 and the device fall
    /// back to its own ASCII renderer (e.g. an ESP32 monitoring natively).
    func screenRGB565() -> Data {
        ensureScreen()
        lock.lock()
        defer { lock.unlock() }
        return cachedRGB565
    }

    /// RLE-packed variant for the serial asset upload.
    func wiredScreenSnapshot() -> WeatherMonitor.WiredScreenSnapshot? {
        ensureScreen()
        lock.lock()
        defer { lock.unlock() }
        guard cachedScreenRevision >= 0,
              cachedRGB565.count == Self.screenSize * Self.screenSize * 2,
              !cachedRLE565.isEmpty else { return nil }
        return WeatherMonitor.WiredScreenSnapshot(
            revision: cachedScreenRevision,
            encoded: cachedRLE565,
            decodedSize: cachedRGB565.count
        )
    }

    /// The /printer envelope with the device-facing screen_rev injected.
    func envelopeJSON() -> Data {
        let status = statusProvider()
        ensureScreen(for: status)
        lock.lock()
        let revision = cachedScreenRevision
        lock.unlock()
        return Self.injectScreenRev(status.jsonData(), rev: revision)
    }

    // MARK: - testable pieces

    static func injectScreenRev(_ envelope: Data, rev: Int) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: envelope)) as? [String: Any]
        else { return envelope }
        object["screen_rev"] = rev
        return (try? JSONSerialization.data(withJSONObject: object)) ?? envelope
    }

    // MARK: - rendering

    private func ensureScreen() {
        ensureScreen(for: statusProvider())
    }

    private func ensureScreen(for status: PrinterStatus) {
        lock.lock()
        defer { lock.unlock() }
        guard status.configured else {
            renderedStatus = nil
            cachedRGB565 = Data()
            cachedRLE565 = Data()
            cachedScreenRevision = -1
            return
        }
        guard status != renderedStatus else { return }
        guard let rgb565 = Self.renderRGB565(status: status) else { return }
        renderedStatus = status
        cachedRGB565 = rgb565
        cachedRLE565 = WeatherMonitor.encodeRGB565PackBits(rgb565)
        cachedScreenRevision += 1
    }

    /// Renders into a 240x240 backing store. PrinterScene draws in top-left
    /// coordinates (it targets flipped views), so declare the context flipped
    /// AND flip the CTM to actually match; memory row 0 then is the visual top
    /// row, which is the order the device blits row by row.
    private static func renderRGB565(status: PrinterStatus) -> Data? {
        let size = screenSize
        guard let context = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        context.saveGState()
        context.translateBy(x: 0, y: CGFloat(size))
        context.scaleBy(x: 1, y: -1)
        PrinterScene.draw(status, deviceOnline: true)
        context.restoreGState()
        NSGraphicsContext.restoreGraphicsState()
        return WeatherMonitor.rgb565Data(context: context, width: size, height: size)
    }
}
