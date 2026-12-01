import AppKit

/// Non-activating so a Chinese input method and its field editor keep keyboard focus.
final class StockSuggestions: NSPanel, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let message = NSTextField(labelWithString: "")
    private var items: [StockSecurity] = []
    private var clickMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private let onPick: (StockSecurity) -> Void
    private let onDismiss: () -> Void
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(onPick: @escaping (StockSecurity) -> Void, onDismiss: @escaping () -> Void) {
        self.onPick = onPick
        self.onDismiss = onDismiss
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        animationBehavior = .none
        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = 6
        box.fillColor = .controlBackgroundColor
        box.borderColor = .separatorColor
        box.borderWidth = 1
        box.contentViewMargins = NSSize(width: 4, height: 4)
        contentView = box
        guard let root = box.contentView else { return }
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.rowHeight = 25
        table.intercellSpacing = .zero
        table.allowsEmptySelection = true
        table.focusRingType = .none
        table.setAccessibilityLabel("匹配的股票")
        for (id, width) in [("name", 145), ("code", 119)] {
            let column = NSTableColumn(identifier: .init(id))
            column.width = CGFloat(width)
            column.resizingMask = id == "name" ? .autoresizingMask : []
            table.addTableColumn(column)
        }
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.action = #selector(pickClicked)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        message.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: 12)
        for v in [scroll, message] as [NSView] { root.addSubview(v); v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: root.topAnchor), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            message.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            message.centerYAnchor.constraint(equalTo: root.centerYAnchor)
        ])
    }

    func show(for field: NSTextField, matches: [StockSecurity], status: String) {
        guard let owner = field.window, owner.isVisible, let screen = owner.screen else { return }
        items = matches
        table.reloadData()
        table.deselectAll(nil)
        if !items.isEmpty { table.scrollRowToVisible(0) }
        message.stringValue = status
        message.isHidden = !items.isEmpty
        scroll.isHidden = items.isEmpty
        let anchor = owner.convertToScreen(field.convert(field.bounds, to: nil))
        let height = CGFloat(max(1, min(6, items.count))) * table.rowHeight + 10
        let width: CGFloat = 282
        let visible = screen.visibleFrame
        let x = min(max(visible.minX, anchor.minX), visible.maxX - width)
        let below = anchor.minY - height - 3
        let y = below >= visible.minY ? below : min(anchor.maxY + 3, visible.maxY - height)
        setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        if parent !== owner {
            owner.addChildWindow(self, ordered: .above)
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self, weak field, weak owner] event in
                if event.window === owner, let field, !field.bounds.contains(field.convert(event.locationInWindow, from: nil)) {
                    self?.onDismiss()
                }
                return event
            }
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: owner, queue: .main) {
                [weak self] _ in self?.onDismiss()
            })
            if let clip = field.enclosingScrollView?.contentView {
                clip.postsBoundsChangedNotifications = true
                observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) {
                    [weak self] _ in self?.onDismiss()
                })
            }
        }
        orderFront(nil)
    }

    func dismiss() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor); self.clickMonitor = nil }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        parent?.removeChildWindow(self)
        orderOut(nil)
    }

    func moveSelection(_ step: Int) {
        guard !items.isEmpty else { return }
        let current = table.selectedRow
        let index = current < 0 ? (step > 0 ? 0 : items.count - 1) : min(items.count - 1, max(0, current + step))
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        table.scrollRowToVisible(index)
    }

    func pickHighlighted() -> Bool {
        let index = table.selectedRow < 0 && items.count == 1 ? 0 : table.selectedRow
        guard items.indices.contains(index) else { return false }
        onPick(items[index])
        return true
    }

    @objc private func pickClicked() {
        let index = table.clickedRow
        if items.indices.contains(index) { onPick(items[index]) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column else { return nil }
        let isName = column.identifier.rawValue == "name"
        let cell = tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTableCellView ?? NSTableCellView()
        if cell.textField == nil {
            cell.identifier = column.identifier
            let label = NSTextField(labelWithString: "")
            label.font = isName ? .systemFont(ofSize: 13, weight: .medium) : .systemFont(ofSize: 11)
            label.textColor = isName ? .labelColor : .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 5),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -5),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        let stock = items[row]
        cell.textField?.stringValue = isName ? stock.name : "\(stock.market)  \(stock.code)"
        cell.toolTip = "\(stock.name) · \(stock.symbol)"
        return cell
    }
}
