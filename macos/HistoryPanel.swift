import AppKit

/// Popover listing the queries run from the editor, newest first.
@MainActor
final class HistoryPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSPopoverDelegate {
    var onOpen: ((HistoryEntry) -> Void)?
    var onClear: (() -> Void)?

    private let popover = NSPopover()
    private let search = NSSearchField()
    private let table = PointerTableView()
    private let empty = NSTextField(labelWithString: "")
    private let clearButton = PointerButton(title: "Limpar histórico…", target: nil, action: nil)
    private var entries: [HistoryEntry] = []
    private var visible: [HistoryEntry] = []
    private let dates: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "pt_BR")
        return formatter
    }()

    func toggle(_ entries: [HistoryEntry], from anchor: NSView) {
        if popover.isShown { popover.close(); return }
        if popover.contentViewController == nil { build() }
        self.entries = entries
        search.stringValue = ""
        reload()
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeFirstResponder(search)
    }

    private func build() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 420))
        search.placeholderString = "Buscar no histórico…"
        search.delegate = self
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("history")))
        table.headerView = nil
        table.rowHeight = 46
        table.intercellSpacing = NSSize(width: 0, height: 4)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(open)
        if #available(macOS 11.0, *) { table.style = .inset }
        table.backgroundColor = .clear
        let scroll = HoverScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.enableHoverScrollers(horizontal: false)
        empty.textColor = .tertiaryLabelColor
        empty.alignment = .center
        clearButton.target = self
        clearButton.action = #selector(clear)
        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small
        let hint = NSTextField(labelWithString: "Clique para abrir no editor")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        for subview in [search, scroll, empty, clearButton, hint] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 480), view.heightAnchor.constraint(equalToConstant: 420),
            search.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            search.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            search.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            scroll.bottomAnchor.constraint(equalTo: clearButton.topAnchor, constant: -8),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            clearButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            clearButton.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
            hint.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            hint.centerYAnchor.constraint(equalTo: clearButton.centerYAnchor),
        ])
        let controller = NSViewController()
        controller.view = view
        popover.contentViewController = controller
        popover.behavior = .transient
        Glass.modernize(view)
    }

    private func reload() {
        let needle = search.stringValue.trimmingCharacters(in: .whitespaces)
        visible = needle.isEmpty ? entries : entries.filter { $0.sql.localizedCaseInsensitiveContains(needle) || $0.connection.localizedCaseInsensitiveContains(needle) }
        table.reloadData()
        empty.stringValue = entries.isEmpty ? "As consultas executadas aparecem aqui" : "Nada encontrado"
        empty.isHidden = !visible.isEmpty
        clearButton.isEnabled = !entries.isEmpty
    }

    func controlTextDidChange(_ notification: Notification) { reload() }

    /// ↩ opens the first match, ↓ moves into the list.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)), !visible.isEmpty { choose(max(0, table.selectedRow)); return true }
        if selector == #selector(NSResponder.moveDown(_:)) || selector == #selector(NSResponder.moveUp(_:)), !visible.isEmpty {
            let step = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let next = table.selectedRow < 0 ? 0 : min(visible.count - 1, max(0, table.selectedRow + step))
            table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            table.scrollRowToVisible(next)
            return true
        }
        return false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = visible[row]
        let sql = NSTextField(labelWithString: entry.sql.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        sql.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        sql.lineBreakMode = .byTruncatingTail
        var details = [dates.localizedString(for: entry.date, relativeTo: Date()), entry.connection]
        if entry.failed { details.append("falhou") }
        let subtitle = NSTextField(labelWithString: details.joined(separator: " · "))
        subtitle.font = .systemFont(ofSize: 10.5)
        subtitle.textColor = entry.failed ? .systemRed : .secondaryLabelColor
        let cell = NSTableCellView()
        for label in [sql, subtitle] {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.addSubview(label)
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6).isActive = true
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6).isActive = true
        }
        sql.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6).isActive = true
        subtitle.topAnchor.constraint(equalTo: sql.bottomAnchor, constant: 3).isActive = true
        cell.toolTip = String(entry.sql.prefix(2000))
        return cell
    }

    @objc private func open() { choose(table.clickedRow) }

    private func choose(_ row: Int) {
        guard row >= 0, row < visible.count else { return }
        let entry = visible[row]
        popover.close()
        onOpen?(entry)
    }

    @objc private func clear() {
        popover.close()
        onClear?()
    }
}
