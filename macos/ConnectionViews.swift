import AppKit

extension ConnectionColor {
    var color: NSColor {
        switch self {
        case .green: return .systemGreen
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        case .orange: return .systemOrange
        case .red: return .systemRed
        case .gray: return .systemGray
        }
    }

    var dot: NSImage {
        let color = color
        return NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }
}

/// The current connection as a sidebar switcher: color badge, name, one line of
/// context and a chevron. Opens the list of saved connections.
@MainActor
final class ConnectionPill: PointerButton {
    private var color = ConnectionColor.gray
    private var name = ""
    private var detail = ""
    private var locked = false
    private var hovering = false

    func show(name: String, location: String, color: ConnectionColor, readOnly: Bool, state: String?) {
        // An unnamed connection is called "database · host": split it over the two lines.
        let parts = name == location ? name.components(separatedBy: " · ") : [name, location]
        self.name = parts[0]
        self.color = color
        locked = readOnly && state == nil
        detail = state ?? (readOnly ? "Somente leitura" : parts.dropFirst().joined(separator: " · "))
        title = ""
        toolTip = "Trocar de conexão — \(location)"
        setAccessibilityLabel("Conexão \(name)" + (readOnly ? ", somente leitura" : "") + (state.map { ", \($0)" } ?? ""))
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 230, height: 46) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.14 : hovering ? 0.10 : 0.05).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()

        let badge = NSRect(x: 9, y: (bounds.height - 28) / 2, width: 28, height: 28)
        color.color.setFill()
        NSBezierPath(roundedRect: badge, xRadius: 7, yRadius: 7).fill()
        draw(symbol: "cylinder.split.1x2.fill", size: 13, tint: .white, centeredAt: NSPoint(x: badge.midX, y: badge.midY))
        draw(symbol: "chevron.up.chevron.down", size: 10, tint: .secondaryLabelColor, centeredAt: NSPoint(x: bounds.maxX - 16, y: bounds.midY))

        let left = badge.maxX + 10, width = bounds.maxX - 30 - left
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle  // keeps a host's domain visible
        func line(_ text: String, x: CGFloat, fromTop: CGFloat, height: CGFloat, font: NSFont, color: NSColor) {
            let y = isFlipped ? fromTop : bounds.height - fromTop - height
            (text as NSString).draw(with: NSRect(x: x, y: y, width: left + width - x, height: height),
                                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                    attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style], context: nil)
        }
        let twoLines = !detail.isEmpty
        line(name, x: left, fromTop: twoLines ? 7 : 15, height: 17, font: .systemFont(ofSize: 13, weight: .semibold), color: .labelColor)
        guard twoLines else { return }
        if locked { draw(symbol: "lock.fill", size: 9, tint: .secondaryLabelColor, centeredAt: NSPoint(x: left + 4, y: isFlipped ? 31 : bounds.height - 31)) }
        line(detail, x: locked ? left + 12 : left, fromTop: 24, height: 15, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
    }

    private func draw(symbol: String, size: CGFloat, tint: NSColor, centeredAt center: NSPoint) {
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium)) else { return }
        let image = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            tint.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.draw(in: NSRect(x: center.x - image.size.width / 2, y: center.y - image.size.height / 2, width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// Row of round color swatches; the chosen one has a ring.
@MainActor
final class SwatchPicker: NSStackView {
    var selection = ConnectionColor.green { didSet { refresh() } }

    convenience init() {
        self.init(frame: .zero)
        spacing = 8
        for (index, color) in ConnectionColor.allCases.enumerated() {
            let button = PointerButton(title: "", target: self, action: #selector(pick(_:)))
            button.isBordered = false
            button.tag = index
            button.imagePosition = .imageOnly
            button.toolTip = color.title
            button.setAccessibilityLabel(color.title)
            button.widthAnchor.constraint(equalToConstant: 22).isActive = true
            button.heightAnchor.constraint(equalToConstant: 22).isActive = true
            addArrangedSubview(button)
        }
        refresh()
    }

    private func refresh() {
        for case let button as NSButton in arrangedSubviews {
            let color = ConnectionColor.allCases[button.tag], selected = color == selection
            button.image = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { rect in
                color.color.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 4, dy: 4)).fill()
                if selected {
                    NSColor.labelColor.setStroke()
                    let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
                    ring.lineWidth = 1.5
                    ring.stroke()
                }
                return true
            }
            button.setAccessibilityValue(selected ? "selecionada" : "")
        }
    }

    @objc private func pick(_ sender: NSButton) { selection = ConnectionColor.allCases[sender.tag] }
}

/// Sheet to create or edit a saved connection.
@MainActor
final class ConnectionEditor: NSObject {
    var onSave: ((SavedConnection) -> Void)?
    var onDelete: ((SavedConnection) -> Void)?

    private weak var parent: NSWindow?
    private var sheet: NSWindow!
    private var editing: SavedConnection?

    private let heading = NSTextField(labelWithString: "")
    private let nameField = NSTextField()
    private let swatches = SwatchPicker()
    private let secureURLField = NSSecureTextField()
    private let visibleURLField = NSTextField()
    private let revealButton = PointerButton(checkboxWithTitle: "Mostrar URL", target: nil, action: nil)
    private let modePicker = PointerSegmentedControl(labels: ["URL", "Parâmetros"], trackingMode: .selectOne, target: nil, action: nil)
    private let hostField = NSTextField(), portField = NSTextField(), databaseField = NSTextField(), usernameField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let sslModeField = PointerPopupButton()
    private let readOnlyButton = PointerButton(checkboxWithTitle: "Somente leitura", target: nil, action: nil)
    private let problem = NSTextField(labelWithString: "")
    private let deleteButton = PointerButton(title: "Excluir…", target: nil, action: nil)
    private var urlRows: [NSView] = []
    private var parameterRows: [NSView] = []

    /// `connection` nil creates a new one.
    func present(_ connection: SavedConnection?, in window: NSWindow) {
        guard window.attachedSheet == nil else { return }
        if sheet == nil { build() }
        parent = window
        editing = connection
        heading.stringValue = connection == nil ? "Nova conexão" : "Editar conexão"
        nameField.stringValue = connection?.name ?? ""
        swatches.selection = connection?.color ?? .green
        readOnlyButton.state = connection?.readOnly == true ? .on : .off
        let url = connection?.url ?? ""
        secureURLField.stringValue = url
        visibleURLField.stringValue = url
        for field in [hostField, databaseField, usernameField, passwordField] { field.stringValue = "" }
        portField.stringValue = "5432"
        sslModeField.selectItem(at: 0)
        fillParameters(from: url)
        modePicker.selectedSegment = 0
        modeChanged()
        revealButton.state = .off
        visibleURLField.isHidden = true
        secureURLField.isHidden = false
        deleteButton.isHidden = connection == nil
        problem.stringValue = ""
        fitSheet()
        window.beginSheet(sheet)
        sheet.makeFirstResponder(connection == nil ? nameField : secureURLField)
    }

    private func row(_ label: String, _ control: NSView) -> NSView {
        let title = NSTextField(labelWithString: label)
        title.alignment = .right
        title.textColor = .secondaryLabelColor
        title.widthAnchor.constraint(equalToConstant: 72).isActive = true
        let row = NSStackView(views: [title, control])
        row.spacing = 10
        row.alignment = control is NSStackView && (control as? NSStackView)?.orientation == .vertical ? .firstBaseline : .centerY
        control.widthAnchor.constraint(equalToConstant: 418).isActive = true
        return row
    }

    private func build() {
        sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        heading.font = .boldSystemFont(ofSize: 16)
        nameField.placeholderString = "Ex.: Produção (vazio usa banco · host)"
        secureURLField.placeholderString = "postgresql://usuario:senha@host:5432/banco?sslmode=require"
        visibleURLField.placeholderString = secureURLField.placeholderString
        visibleURLField.lineBreakMode = .byTruncatingMiddle
        for field in [secureURLField, visibleURLField] { field.usesSingleLineMode = true; field.cell?.isScrollable = true }
        hostField.placeholderString = "db.exemplo.com"
        portField.placeholderString = "5432"
        databaseField.placeholderString = "postgres"
        sslModeField.addItems(withTitles: ["require", "prefer", "verify-ca", "verify-full", "disable"])
        revealButton.target = self
        revealButton.action = #selector(toggleReveal)
        modePicker.target = self
        modePicker.action = #selector(modeChanged)

        let urlStack = NSStackView(views: [secureURLField, visibleURLField, revealButton])
        urlStack.orientation = .vertical
        urlStack.alignment = .leading
        urlStack.spacing = 6
        secureURLField.widthAnchor.constraint(equalTo: urlStack.widthAnchor).isActive = true
        visibleURLField.widthAnchor.constraint(equalTo: urlStack.widthAnchor).isActive = true
        urlRows = [row("URL", urlStack)]
        parameterRows = [row("Host", hostField), row("Porta", portField), row("Banco", databaseField),
                         row("Usuário", usernameField), row("Senha", passwordField), row("SSL", sslModeField)]

        let hint = NSTextField(wrappingLabelWithString: "Bloqueia INSERT, UPDATE, DELETE e mudanças de estrutura nesta conexão. É uma trava contra enganos, não substitui permissões no banco. Poolers em modo transação podem ignorá-la.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.preferredMaxLayoutWidth = 418
        let guardStack = NSStackView(views: [readOnlyButton, hint])
        guardStack.orientation = .vertical
        guardStack.alignment = .leading
        guardStack.spacing = 3

        problem.font = .systemFont(ofSize: 12)
        problem.textColor = .systemRed
        deleteButton.target = self
        deleteButton.action = #selector(delete)
        deleteButton.bezelStyle = .rounded
        deleteButton.hasDestructiveAction = true
        let cancel = PointerButton(title: "Cancelar", target: self, action: #selector(close))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        let save = PointerButton(title: "Salvar e conectar", target: self, action: #selector(save))
        save.bezelStyle = .rounded
        save.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [deleteButton, spacer, problem, cancel, save])
        buttons.spacing = 8

        let modeRow = row("Conexão", modePicker)
        let root = NSStackView(views: [heading, row("Nome", nameField), row("Cor", swatches), modeRow] + urlRows + parameterRows + [row("Proteção", guardStack), buttons])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.setCustomSpacing(16, after: heading)
        root.setCustomSpacing(18, after: root.arrangedSubviews[root.arrangedSubviews.count - 2])
        root.translatesAutoresizingMaskIntoConstraints = false
        let content = sheet.contentView!
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            root.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -18),
            buttons.widthAnchor.constraint(equalTo: root.widthAnchor),
        ])
        Glass.modernize(content)
    }

    @objc private func modeChanged() {
        let parameters = modePicker.selectedSegment == 1
        if parameters { fillParameters(from: typedURL) }
        urlRows.forEach { $0.isHidden = parameters }
        parameterRows.forEach { $0.isHidden = !parameters }
        fitSheet()
    }

    /// The two modes have different heights.
    private func fitSheet() {
        guard let content = sheet.contentView, let root = content.subviews.first else { return }
        content.layoutSubtreeIfNeeded()
        sheet.setContentSize(NSSize(width: 540, height: root.fittingSize.height + 36))
    }

    private var typedURL: String { revealButton.state == .on ? visibleURLField.stringValue : secureURLField.stringValue }

    @objc private func toggleReveal() {
        let reveal = revealButton.state == .on
        if reveal { visibleURLField.stringValue = secureURLField.stringValue } else { secureURLField.stringValue = visibleURLField.stringValue }
        secureURLField.isHidden = reveal
        visibleURLField.isHidden = !reveal
        sheet.makeFirstResponder(reveal ? visibleURLField : secureURLField)
    }

    private func fillParameters(from value: String) {
        guard let parts = URLComponents(string: value), parts.scheme?.hasPrefix("postgres") == true else { return }
        hostField.stringValue = parts.host ?? ""
        portField.stringValue = String(parts.port ?? 5432)
        databaseField.stringValue = String(parts.path.dropFirst())
        usernameField.stringValue = parts.user ?? ""
        passwordField.stringValue = parts.password ?? ""
        if let mode = parts.queryItems?.first(where: { $0.name == "sslmode" })?.value,
           let index = sslModeField.itemTitles.firstIndex(of: mode) { sslModeField.selectItem(at: index) }
    }

    private var urlFromParameters: String? {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let database = databaseField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = usernameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !database.isEmpty, !user.isEmpty,
              let port = Int(portField.stringValue), (1...65535).contains(port) else { return nil }
        var parts = URLComponents()
        parts.scheme = "postgresql"
        parts.host = host
        parts.port = port
        parts.user = user
        parts.password = passwordField.stringValue
        parts.path = "/" + database
        parts.queryItems = [URLQueryItem(name: "sslmode", value: sslModeField.titleOfSelectedItem ?? "require")]
        return parts.string
    }

    @objc private func save() {
        let parameters = modePicker.selectedSegment == 1
        guard let url = (parameters ? urlFromParameters : typedURL)?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else {
            problem.stringValue = parameters ? "Preencha host, porta, banco e usuário" : "Cole a URL do banco"
            return
        }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var connection = editing ?? SavedConnection(name: "", url: "")
        connection.name = name.isEmpty ? SavedConnection.defaultName(for: url) : name
        connection.url = url
        connection.color = swatches.selection
        connection.readOnly = readOnlyButton.state == .on
        close()
        onSave?(connection)
    }

    @objc private func delete() {
        guard let editing else { return }
        let alert = NSAlert()
        alert.messageText = "Excluir a conexão “\(editing.name)”?"
        alert.informativeText = "A URL salva será apagada. O banco de dados não é alterado."
        alert.addButton(withTitle: "Excluir").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancelar")
        alert.beginSheetModal(for: sheet) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.close()
            self?.onDelete?(editing)
        }
    }

    @objc private func close() { parent?.endSheet(sheet) }
}
