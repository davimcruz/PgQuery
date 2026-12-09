import AppKit

/// Liquid Glass surfaces (macOS 26+) with the classic blur as a fallback, so
/// the app still runs on macOS 12–25 and builds with older Xcode versions.
@MainActor
enum Glass {
    /// `content` drawn on a glass surface. Size the returned view with
    /// constraints; the content is laid out inside it.
    static func surface(containing content: NSView, cornerRadius: CGFloat,
                        material: NSVisualEffectView.Material = .hudWindow,
                        blending: NSVisualEffectView.BlendingMode = .withinWindow,
                        border: Bool = false) -> NSView {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.contentView = content
            return glass
        }
        #endif
        let blur = NSVisualEffectView()
        blur.material = material
        blur.blendingMode = blending
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = cornerRadius
        blur.layer?.masksToBounds = true
        if border {
            blur.layer?.borderWidth = 1
            blur.layer?.borderColor = NSColor.separatorColor.cgColor
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: blur.leadingAnchor), content.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
            content.topAnchor.constraint(equalTo: blur.topAnchor), content.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
        ])
        return blur
    }

    /// Gives every push button under `root` the glass bezel (macOS 26+).
    /// Prominent buttons keep their `bezelColor` as the glass tint.
    static func modernize(_ root: NSView) {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if let button = root as? NSButton, button.bezelStyle == .rounded, button.isBordered { button.bezelStyle = .glass }
            for view in root.subviews { modernize(view) }
        }
        #endif
    }
}
