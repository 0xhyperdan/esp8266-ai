import AppKit

/// The account window and the screen mirror use the same 240-point composition.
enum PortfolioScene {
    // Use the panel's RGB565 values so the mirror has the same palette.
    private static func color(_ rgb565: UInt16) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb565 >> 11) & 31) / 31,
                green: CGFloat((rgb565 >> 5) & 63) / 63,
                blue: CGFloat(rgb565 & 31) / 31, alpha: 1)
    }
    private static let background = color(0x0000), ink = color(0xFFFF)
    private static let muted = color(0xDEFB), line = color(0x6B4D)
    private static let gold = color(0xFE69), amber = color(0xFCC0)
    private static let rise = color(0xFA06), fallColor = color(0x0746)

    private static func tone(_ dir: Int) -> NSColor { dir > 0 ? rise : dir < 0 ? fallColor : ink }

    private static func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat,
                            _ color: NSColor, radius: CGFloat = 0) {
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h),
                     xRadius: radius, yRadius: radius).fill()
    }

    private static func label(_ string: String, x: CGFloat, y: CGFloat, width: CGFloat,
                              size: CGFloat, color: NSColor, weight: NSFont.Weight = .regular,
                              align: NSTextAlignment = .left, numeric: Bool = false) {
        let style = NSMutableParagraphStyle()
        style.alignment = align
        style.lineBreakMode = .byTruncatingTail
        var pointSize = size
        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color, .paragraphStyle: style]
        repeat {
            attributes[.font] = numeric ? NSFont.monospacedDigitSystemFont(ofSize: pointSize, weight: weight)
                                        : NSFont.systemFont(ofSize: pointSize, weight: weight)
            if (string as NSString).size(withAttributes: attributes).width <= width { break }
            pointSize -= 0.5
        } while pointSize >= 9
        (string as NSString).draw(in: NSRect(x: x, y: y, width: width, height: ceil(size * 1.45)),
                                  withAttributes: attributes)
    }

    static func draw(_ page: PortfolioPage, time: TimeInterval, changedAt: TimeInterval,
                     dailyChangedAt: TimeInterval = -.infinity, reduceMotion: Bool = false) {
        box(0, 0, 240, 240, background)
        for (i, h) in [5, 9, 12].enumerated() {
            box(CGFloat(13 + i * 4), CGFloat(25 - h), 2, CGFloat(h), gold)
        }
        label("持仓总览", x: 35, y: 8, width: 94, size: 15, color: ink, weight: .semibold)
        box(12, 33, 216, 1, line)
        let status: (String, NSColor)
        switch page.state {
        case .empty: status = ("待配置", muted)
        case .waiting: status = ("待报价", gold)
        case .live: status = ("盘中", fallColor)
        case .snapshot: status = ("休市快照", muted)
        case .stale: status = ("行情延迟", amber)
        }
        let statusWidth = CGFloat(status.0.count * 12)
        let dotX = 225 - statusWidth - 7
        if page.state == .live && !reduceMotion {
            let step = Int(time / 0.32) % 4
            if step != 0 {
                let radius: CGFloat = step == 2 ? 4 : 3
                let ring = NSBezierPath(ovalIn: NSRect(x: dotX - radius, y: 19 - radius,
                                                       width: 2 * radius, height: 2 * radius))
                status.1.setStroke()
                ring.stroke()
            }
        }
        box(dotX - 2, 17, 4, 4, status.1, radius: 2)
        label(status.0, x: 225 - statusWidth, y: 11, width: statusWidth + 4,
              size: 11, color: status.1, align: .right)
        guard page.state != .empty else {
            box(99, 70, 42, 34, gold, radius: 7)
            for (i, h) in [8, 14, 21].enumerated() {
                box(CGFloat(108 + i * 9), CGFloat(98 - h), 5, CGFloat(h), background)
            }
            label("添加第一笔持仓", x: 13, y: 116, width: 214, size: 19, color: ink,
                  weight: .semibold, align: .center)
            label("在 Mac 菜单栏打开「股票账户与持仓」", x: 12, y: 157, width: 216,
                  size: 11, color: muted, align: .center)
            return
        }
        box(12, 118, 216, 1, line)
        box(101, 9, 39, 17, gold, radius: 4)
        label(page.currency, x: 101, y: 10, width: 39, size: 11, color: background,
              weight: .semibold, align: .center)
        box(120, 42, 1, 65, line)
        let floatFlash = time - changedAt
        if page.state == .live && !reduceMotion && floatFlash >= 0 && floatFlash < 0.6 {
            let height: CGFloat = floatFlash < 0.28 ? 28 : 12
            box(125, 61 + (28 - height) / 2, 2, height, tone(page.dir))
        }
        let dailyDirection = page.dailyPnl == nil || page.dailyPnl == "--" ? 0 : (page.dailyDir ?? 0)
        let dailyFlash = time - dailyChangedAt
        if page.state == .live && !reduceMotion && dailyFlash >= 0 && dailyFlash < 0.6 {
            let height: CGFloat = dailyFlash < 0.28 ? 28 : 12
            box(13, 61 + (28 - height) / 2, 2, height, tone(dailyDirection))
        }
        label("今日盈亏", x: 18, y: 42, width: 100, size: 11, color: muted)
        label("浮动盈亏", x: 132, y: 42, width: 100, size: 11, color: muted)
        label(page.dailyPnl ?? "--", x: 18, y: 57, width: 98, size: 20,
              color: tone(dailyDirection), weight: .bold, numeric: true)
        label(page.pnl, x: 132, y: 57, width: 98, size: 20,
              color: tone(page.dir), weight: .bold, numeric: true)
        label(page.dailyPct ?? "--", x: 18, y: 91, width: 98, size: 13,
              color: tone(dailyDirection), weight: .medium, numeric: true)
        label(page.pct, x: 132, y: 91, width: 98, size: 13,
              color: tone(page.dir), weight: .medium, numeric: true)
        label("持仓市值", x: 12, y: 125, width: 100, size: 10, color: muted)
        label("持仓成本", x: 132, y: 125, width: 96, size: 10, color: muted)
        box(120, 128, 1, 26, line)
        label(page.value, x: 12, y: 139, width: 103, size: 16, color: ink, weight: .semibold, numeric: true)
        label(page.cost, x: 132, y: 139, width: 97, size: 16, color: ink, weight: .semibold, numeric: true)
        box(12, 164, 216, 1, line)
        let pageText = page.pages > 1 ? "持仓  \(page.page)/\(page.pages)" : "持仓"
        label(pageText, x: 12, y: 169, width: 78, size: 10, color: muted)
        label("当日", x: 86, y: 169, width: 70, size: 10, color: muted, align: .right)
        label("浮动", x: 163, y: 169, width: 65, size: 10, color: muted, align: .right)
        for (i, row) in page.rows.prefix(2).enumerated() {
            let y = CGFloat(184 + 27 * i)
            box(12, y + 4, 3, 12, tone(row.dir), radius: 1)
            label(row.name ?? row.code, x: 20, y: y, width: 65, size: 13, color: ink, weight: .semibold)
            let detail = [row.market, row.name == nil ? nil : row.code].compactMap { $0 }.joined(separator: " ")
            label(detail, x: 20, y: y + 15, width: 73, size: 9, color: muted, numeric: true)
            label(row.dailyPnl ?? "--", x: 87, y: y + 2, width: 69, size: 13,
                  color: tone(row.dailyPnl == nil || row.dailyPnl == "--" ? 0 : (row.dailyDir ?? 0)), align: .right, numeric: true)
            label(row.pnl, x: 160, y: y, width: 68, size: 13,
                  color: tone(row.dir), align: .right, numeric: true)
            label(row.pct, x: 160, y: y + 15, width: 68, size: 9,
                  color: tone(row.dir), align: .right, numeric: true)
        }
    }
}
