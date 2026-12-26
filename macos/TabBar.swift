import AppKit

/// The editor tabs: click to switch, × to close (shown on the active or
/// hovered tab), + for a new one.
@MainActor
final class TabBar: NSView {
    struct Item { var id: Int; var title: String; var running: Bool }

    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onNew: (() -> Void)?

    private let stack = NSStackView()
    private let scroll = NSScrollView()

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        // With many tabs the strip scrolls sideways instead of squeezing.
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let document = NSView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.bottomAnchor.constraint(equalTo: scroll.contentView.bottomAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor), stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: document.centerYAnchor),
            heightAnchor.constraint(equalToConstant: 28),
        ])
        setContentHuggingPriority(.init(1), for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ items: [Item], active: Int) {
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        var activeView: NSView?
        for (index, item) in items.enumerated() {
            let view = TabView(item: item, active: item.id == active, shortcut: index < 9 ? "⌘\(index + 1)" : nil)
            view.onSelect = { [weak self] in self?.onSelect?(item.id) }
            view.onClose = { [weak self] in self?.onClose?(item.id) }
            stack.addArrangedSubview(view)
            if item.id == active { activeView = view }
        }
        let add = PointerButton(image: NSImage(systemSymbolName: "plus", accessibilityDescription: "Nova aba")!, target: self, action: #selector(newTab))
        add.isBordered = false
        add.toolTip = "Nova aba (⌘T)"
        add.widthAnchor.constraint(equalToConstant: 26).isActive = true
        add.heightAnchor.constraint(equalToConstant: 24).isActive = true
        stack.addArrangedSubview(add)
        layoutSubtreeIfNeeded()
        if let activeView { activeView.scrollToVisible(activeView.bounds) }
    }

    @objc private func newTab() { onNew?() }
}

@MainActor
private final class TabView: NSView {
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    private let active: Bool
    private var hovered = false { didSet { close.alphaValue = active || hovered ? 1 : 0; needsDisplay = true } }
    private let close = PointerButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Fechar aba")!, target: nil, action: nil)

    init(item: TabBar.Item, active: Bool, shortcut: String?) {
        self.active = active
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = shortcut.map { "\(item.title) (\($0))" } ?? item.title
        let title = NSTextField(labelWithString: item.title)
        title.font = .systemFont(ofSize: 12, weight: active ? .semibold : .regular)
        title.textColor = active ? .labelColor : .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        close.isBordered = false
        close.imageScaling = .scaleProportionallyDown
        close.symbolConfiguration = .init(pointSize: 8.5, weight: .semibold)
        close.contentTintColor = .secondaryLabelColor
        close.toolTip = "Fechar aba (⌘W)"
        close.target = self
        close.action = #selector(closeTab)
        close.alphaValue = active ? 1 : 0
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isHidden = !item.running
        if item.running { spinner.startAnimation(nil) }
        let content = NSStackView(views: [spinner, title, close])
        content.spacing = 5
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 16), close.heightAnchor.constraint(equalToConstant: 16),
            title.widthAnchor.constraint(lessThanOrEqualToConstant: 160),
            heightAnchor.constraint(equalToConstant: 26),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(item.title)
        setAccessibilityValue(active ? 1 : 0)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        if active {
            NSColor.labelColor.withAlphaComponent(0.1).setFill(); path.fill()
            NSColor.separatorColor.setStroke(); path.stroke()
        } else if hovered {
            NSColor.labelColor.withAlphaComponent(0.05).setFill(); path.fill()
        }
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        super.updateTrackingAreas()
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func mouseDown(with event: NSEvent) { onSelect?() }
    override func otherMouseDown(with event: NSEvent) { onClose?() }  // middle click
    override func accessibilityPerformPress() -> Bool { onSelect?(); return true }
    @objc private func closeTab() { onClose?() }
}
