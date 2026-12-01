import AppKit

final class PortfolioWindowController: NSWindowController, NSWindowDelegate {
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    private final class Fields {
        struct Draft: Equatable {
            let row: ObjectIdentifier
            let revision: Int
            let cost, quantity: String
            let currency: String?
        }

        let stock: PortfolioStockField
        let cost = NSTextField(), quantity = NSTextField()
        let currency = NSPopUpButton()
        let remove = NSButton()

        // A pending Save belongs to the exact row and draft that the user submitted.
        var draft: Draft {
            Draft(row: ObjectIdentifier(self), revision: stock.editRevision, cost: cost.stringValue,
                  quantity: quantity.stringValue, currency: currency.titleOfSelectedItem)
        }

        func input(at index: Int, retry: Bool, afterMatching: @escaping () -> Void) throws -> PortfolioHolding.Input {
            .init(symbol: try stock.symbolForSaving(row: index, retry: retry, afterMatching: afterMatching),
                  cost: cost.stringValue, quantity: quantity.stringValue,
                  currency: QuoteCurrency(rawValue: currency.titleOfSelectedItem ?? ""))
        }

        init(_ position: PortfolioHolding?, monitor: StockMonitor) {
            stock = PortfolioStockField(symbol: position?.symbol, monitor: monitor)
            cost.placeholderString = "0.00"
            quantity.placeholderString = "100"
            for (view, label) in [(cost, "每股成本价"), (quantity, "持仓数量")] {
                view.setAccessibilityLabel(label)
                view.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                view.alignment = .right
            }
            stock.setContentHuggingPriority(.defaultLow, for: .horizontal)
            stock.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            currency.addItems(withTitles: ["自动"] + QuoteCurrency.allCases.map(\.rawValue))
            currency.toolTip = "选择行情实际使用的币种。自动按 A 股、港股、美股分别取 CNY、HKD、USD。"
            currency.setAccessibilityLabel("报价币种")
            remove.title = ""
            remove.bezelStyle = .inline
            remove.image = NSImage(systemSymbolName: "minus.circle", accessibilityDescription: "移除此持仓")
            remove.imagePosition = .imageOnly
            remove.imageScaling = .scaleNone
            remove.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            remove.isBordered = false
            remove.toolTip = "移除此持仓"
            remove.setAccessibilityLabel("移除此持仓")
            NSLayoutConstraint.activate([
                currency.widthAnchor.constraint(equalToConstant: 76),
                remove.widthAnchor.constraint(equalToConstant: 24),
                remove.heightAnchor.constraint(equalToConstant: 24)
            ])
            if let position {
                cost.stringValue = NSDecimalNumber(decimal: position.unitCost).stringValue
                quantity.stringValue = NSDecimalNumber(decimal: position.quantity).stringValue
                if position.currency != .standard(for: position.symbol) {
                    currency.selectItem(withTitle: position.currency.rawValue)
                }
            }
        }
    }

    private let monitor: StockMonitor
    private let preview = MirrorView()
    private let grid = NSGridView()
    private let scroll = NSScrollView()
    private let rowContainer = Document()
    private let message = NSTextField(wrappingLabelWithString: "")
    private var fields: [Fields] = []
    private var saveAttempt = 0
    private var timer: Timer?
    private var lastPageRead = Date.distantPast

    init(monitor: StockMonitor) {
        self.monitor = monitor
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 320),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered,
                              defer: false)
        window.contentMinSize = NSSize(width: 740, height: 310)
        window.title = "股票账户与持仓"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent()
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func present() {
        if window?.isVisible != true {
            loadSavedHoldings()
        }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        updatePreview(force: true)
        if timer == nil {
            let tick = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.updatePreview() }
            RunLoop.main.add(tick, forMode: .common)
            timer = tick
        }
    }

    func loadSavedHoldings() {
        rebuildRows()
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        message.stringValue = ""
        updatePreview(force: true)
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        saveAttempt += 1
        fields.forEach { $0.stock.dismissSuggestions() }
    }

    private func updatePreview(force: Bool = false) {
        let now = Date()
        if force || now.timeIntervalSince(lastPageRead) >= 1 {
            lastPageRead = now
            fields.forEach { $0.stock.refreshCachedName() }
            let page = monitor.portfolioPage(at: now)
            if force || page != preview.portfolioPage {
                preview.portfolioPage = page
                preview.needsDisplay = true
            }
        }
        if preview.portfolioPage.state == .live && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            preview.needsDisplay = true
        }
    }

    private func buildContent() {
        guard let content = window?.contentView else { return }
        preview.portfolioMode = true
        let previewTitle = NSTextField(labelWithString: "小屏预览")
        previewTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        previewTitle.textColor = .secondaryLabelColor
        let divider = NSBox()
        divider.boxType = .separator
        let footerRule = NSBox()
        footerRule.boxType = .separator
        let title = NSTextField(labelWithString: "持仓设置")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        let hint = NSTextField(wrappingLabelWithString: "输入代码可自动匹配，也可按名称搜索。成本价按每股填写。")
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 12)
        message.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: 11)
        let add = NSButton(title: "添加持仓", target: self, action: #selector(addRow))
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        add.imagePosition = .imageLeading
        let save = NSButton(title: "保存持仓", target: self, action: #selector(saveHoldings))
        save.keyEquivalent = "\r"
        let heading = ["股票", "成本价", "数量", "币种", ""].enumerated().map { index, string -> NSView in
            let label = NSTextField(labelWithString: string)
            label.font = .systemFont(ofSize: 11, weight: .medium)
            label.textColor = .secondaryLabelColor
            if index == 1 || index == 2 { label.alignment = .right }
            if index == 3 { label.alignment = .center }
            return label
        }
        grid.addRow(with: heading)
        grid.columnSpacing = 8
        grid.rowSpacing = 8
        grid.yPlacement = .center
        grid.xPlacement = .fill
        for (index, width) in [86, 72, 76, 24].enumerated() {
            grid.column(at: index + 1).width = CGFloat(width)
        }
        grid.column(at: 4).xPlacement = .center
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = rowContainer
        rowContainer.translatesAutoresizingMaskIntoConstraints = false
        grid.translatesAutoresizingMaskIntoConstraints = false
        rowContainer.addSubview(grid)
        NSLayoutConstraint.activate([
            rowContainer.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            rowContainer.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            rowContainer.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            grid.leadingAnchor.constraint(equalTo: rowContainer.leadingAnchor, constant: 1),
            grid.trailingAnchor.constraint(equalTo: rowContainer.trailingAnchor, constant: -2),
            grid.topAnchor.constraint(equalTo: rowContainer.topAnchor, constant: 2),
            grid.bottomAnchor.constraint(equalTo: rowContainer.bottomAnchor, constant: -3)
        ])
        for view in [previewTitle, preview, divider, title, hint, scroll, footerRule, message, add, save] as [NSView] {
            content.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            previewTitle.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
            previewTitle.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            preview.topAnchor.constraint(equalTo: previewTitle.bottomAnchor, constant: 14),
            preview.widthAnchor.constraint(equalToConstant: 240), preview.heightAnchor.constraint(equalToConstant: 240),
            divider.leadingAnchor.constraint(equalTo: preview.trailingAnchor, constant: 18),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            divider.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            title.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: 18),
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            title.trailingAnchor.constraint(lessThanOrEqualTo: add.leadingAnchor, constant: -8),
            add.trailingAnchor.constraint(equalTo: hint.trailingAnchor),
            add.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            hint.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            hint.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            hint.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: hint.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 14),
            scroll.bottomAnchor.constraint(equalTo: footerRule.topAnchor, constant: -8),
            footerRule.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            footerRule.trailingAnchor.constraint(equalTo: hint.trailingAnchor),
            footerRule.heightAnchor.constraint(equalToConstant: 1),
            footerRule.bottomAnchor.constraint(equalTo: save.topAnchor, constant: -12),
            message.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            message.trailingAnchor.constraint(equalTo: save.leadingAnchor, constant: -10),
            message.centerYAnchor.constraint(equalTo: save.centerYAnchor),
            save.trailingAnchor.constraint(equalTo: hint.trailingAnchor),
            save.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
        ])
    }

    private func rebuildRows() {
        while grid.numberOfRows > 1 { detachRow(at: grid.numberOfRows - 1) }
        fields.removeAll()
        for position in monitor.holdings { append(position) }
        if fields.isEmpty { append(nil) }
    }

    private func append(_ position: PortfolioHolding?) {
        let row = Fields(position, monitor: monitor)
        row.remove.target = self
        row.remove.action = #selector(removeRow(_:))
        fields.append(row)
        grid.addRow(with: [row.stock, row.cost, row.quantity, row.currency, row.remove])
    }

    private func detachRow(at index: Int) {
        // Removing an NSGridRow can leave its cell views in the view hierarchy.
        for column in 0..<grid.numberOfColumns {
            let cell = grid.cell(atColumnIndex: column, rowIndex: index)
            let view = cell.contentView
            cell.contentView = nil
            view?.removeFromSuperview()
        }
        grid.removeRow(at: index)
    }

    @objc private func addRow() {
        append(nil)
        rowContainer.layoutSubtreeIfNeeded()
        if let field = fields.last?.stock {
            field.scrollToVisible(field.bounds)
            window?.makeFirstResponder(field)
        }
    }

    @objc private func removeRow(_ sender: NSButton) {
        guard let index = fields.firstIndex(where: { $0.remove === sender }) else { return }
        fields.remove(at: index)
        detachRow(at: index + 1)
        if fields.isEmpty { append(nil) }
    }

    @objc private func saveHoldings() {
        save(retryLookup: true)
    }

    private func save(retryLookup: Bool) {
        saveAttempt += 1
        let attempt = saveAttempt, draft = fields.map(\.draft)
        let afterMatching: () -> Void = { [weak self] in
            guard let self, self.saveAttempt == attempt, self.fields.map(\.draft) == draft else { return }
            self.save(retryLookup: false)
        }
        do {
            let inputs = try fields.enumerated().map { try $0.element.input(at: $0.offset, retry: retryLookup, afterMatching: afterMatching) }
            let positions = try PortfolioHolding.validate(inputs)
            try monitor.updateHoldings(positions)
            rebuildRows()
            updatePreview(force: true)
            message.textColor = .secondaryLabelColor
            message.stringValue = positions.isEmpty ? "已清空持仓。" : "已保存 \(positions.count) 笔持仓。"
        } catch {
            message.textColor = .systemRed
            message.stringValue = error.localizedDescription
            if let error = error as? PortfolioHolding.InputError, fields.indices.contains(error.row) {
                let field = fields[error.row].stock
                field.scrollToVisible(field.bounds)
                field.offerChoicesAfterSave()
            }
        }
    }
}
