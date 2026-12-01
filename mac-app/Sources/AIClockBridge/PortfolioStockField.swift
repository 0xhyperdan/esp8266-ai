import AppKit

final class PortfolioStockField: NSTextField, NSTextFieldDelegate {
    private let monitor: StockMonitor
    private var selection: (symbol: String, title: String)?
    private var debounce: DispatchWorkItem?
    private var request: Task<Void, Never>?
    private var displayingSelection = false
    private var suggestions: StockSuggestions?
    private var searchedText: String?
    private var matches: [StockSecurity] = []
    private var available = false, searching = false, wantsList = false
    private var afterSearch: (() -> Void)?
    private(set) var editRevision = 0

    init(symbol: String?, monitor: StockMonitor) {
        self.monitor = monitor
        super.init(frame: .zero)
        delegate = self
        font = .systemFont(ofSize: 13)
        placeholderString = "名称或代码"
        setAccessibilityLabel("股票名称或代码")
        if let symbol {
            display(symbol: symbol, name: monitor.companyName(for: symbol))
            if selection?.title == symbol {
                monitor.resolveCompanyName(for: symbol) { [weak self] name in
                    guard let self, !self.composing, let name, self.selectedSymbol == symbol else { return }
                    self.display(symbol: symbol, name: name)
                }
            }
        }
    }

    required init?(coder: NSCoder) { nil }

    private var text: String {
        (currentEditor()?.string ?? stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var selectedSymbol: String? { selection?.title == text ? selection?.symbol : nil }
    private var composing: Bool { (currentEditor() as? NSTextView)?.hasMarkedText() == true }

    private func display(symbol: String, name: String?) {
        displayingSelection = true
        defer { displayingSelection = false }
        let title = name ?? symbol
        selection = (symbol, title)
        toolTip = "\(title) · \(symbol)"
        stringValue = title
        if let editor = currentEditor() as? NSTextView, editor.string != title {
            editor.string = title
            editor.setSelectedRange(NSRange(location: 0, length: title.utf16.count))
        }
    }

    func refreshCachedName() {
        guard !composing, let symbol = selectedSymbol, let name = monitor.companyName(for: symbol),
              name != selection?.title else { return }
        display(symbol: symbol, name: name)
    }

    private func choose(_ stock: StockSecurity) {
        monitor.rememberSecurity(stock)
        display(symbol: stock.symbol, name: stock.name)
        dismissSuggestions()
    }

    func dismissSuggestions() {
        wantsList = false
        suggestions?.dismiss()
        suggestions = nil
    }

    private func showSuggestions() {
        guard wantsList, window?.isVisible == true, currentEditor() != nil else { return }
        let panel = suggestions ?? StockSuggestions(onPick: { [weak self] stock in self?.choose(stock) },
                                                     onDismiss: { [weak self] in self?.dismissSuggestions() })
        suggestions = panel
        let status = searching ? "正在查找…" : available ? "没有找到匹配的股票" : "暂时无法连接股票目录"
        panel.show(for: self, matches: matches, status: status)
    }

    private func search(retry: Bool = false) {
        debounce?.cancel()
        debounce = nil
        let query = text
        guard !composing, selectedSymbol == nil, !query.isEmpty else { return }
        if searchedText == query && !(retry && !searching && !available) { showSuggestions(); return }
        request?.cancel()
        let revision = editRevision
        searchedText = query
        searching = true
        matches = []
        showSuggestions()
        let task = monitor.searchSecurities(query) { [weak self] results in
            guard let self, !self.composing, self.editRevision == revision, self.text == query,
                  self.selectedSymbol == nil else { return }
            self.request = nil
            self.searching = false
            self.available = results.directoryAvailable
            self.matches = results.matches
            if let exact = results.exactCode {
                self.choose(exact)
            } else {
                self.showSuggestions()
            }
            let finish = self.afterSearch
            self.afterSearch = nil
            finish?()
        }
        if searching { request = task }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard !displayingSelection else { return }
        editRevision += 1
        debounce?.cancel()
        request?.cancel()
        request = nil
        searchedText = nil
        afterSearch = nil
        selection = nil
        toolTip = nil
        matches = []
        searching = false
        dismissSuggestions()
        guard !text.isEmpty, !composing else { return }
        wantsList = true
        let work = DispatchWorkItem { [weak self] in self?.search() }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        if selectedSymbol == nil && !text.isEmpty { wantsList = true; search() }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        dismissSuggestions()
        if selectedSymbol == nil && !text.isEmpty { search() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            guard wantsList else { return false }
            editRevision += 1
            debounce?.cancel()
            request?.cancel()
            searchedText = nil
            searching = false
            afterSearch = nil
            dismissSuggestions()
            return true
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard selectedSymbol == nil, !text.isEmpty else { return false }
            wantsList = true
            if suggestions == nil { search() }
            suggestions?.moveSelection(selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            guard selectedSymbol == nil, !text.isEmpty else { return false }
            if suggestions?.pickHighlighted() != true {
                wantsList = true
                search(retry: true)
                suggestions?.moveSelection(1)
            }
            return true
        default: return false
        }
    }

    func symbolForSaving(row: Int, retry: Bool, afterMatching: @escaping () -> Void) throws -> String {
        if composing { throw PortfolioHolding.InputError(row: row, message: "请先完成股票名称输入。") }
        if text.isEmpty { return "" }
        if let selectedSymbol { return selectedSymbol }
        search(retry: retry)
        if let selectedSymbol { return selectedSymbol }
        if searching {
            afterSearch = afterMatching
            throw PortfolioHolding.InputError(row: row, message: "正在匹配股票…")
        }
        let message = matches.isEmpty ? (available ? "没有找到这只股票，请修改名称或代码。" : "无法确认股票，请检查网络后重试。")
                                      : "请从候选中选择股票，并核对市场和代码。"
        throw PortfolioHolding.InputError(row: row, message: message)
    }

    func offerChoicesAfterSave() {
        guard selectedSymbol == nil, !text.isEmpty, !searching else { return }
        window?.makeFirstResponder(self)
        wantsList = true
        showSuggestions()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            editRevision += 1
            debounce?.cancel()
            request?.cancel()
            afterSearch = nil
            dismissSuggestions()
        }
        super.viewWillMove(toWindow: newWindow)
    }
}
