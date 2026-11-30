import AppKit

final class ChainWaitingPanel: NSPanel {
    private let heading = NSTextField(labelWithString: "")

    init() {
        let size = NSSize(width: 320, height: 68)
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none

        let background = NSView()
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor(srgbRed: 0.14, green: 0.15, blue: 0.17, alpha: 0.98).cgColor
        background.layer?.cornerRadius = 10
        contentView = background

        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.textColor = .white
        heading.lineBreakMode = .byTruncatingTail
        let instruction = NSTextField(labelWithString: "Select the last device and run the same command.")
        instruction.font = .systemFont(ofSize: 11)
        instruction.textColor = NSColor(white: 0.83, alpha: 1)

        for label in [heading, instruction] {
            label.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 16),
                label.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -16)
            ])
        }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: background.topAnchor, constant: 15),
            instruction.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 5)
        ])
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(start: String, on screen: NSScreen) {
        let title = "Chain starts at \(start)"
        if heading.stringValue != title { heading.stringValue = title }
        if !isVisible {
            let visible = screen.visibleFrame
            setFrameOrigin(NSPoint(x: visible.maxX - frame.width - 20, y: visible.maxY - frame.height - 20))
            orderFrontRegardless()
        }
    }
}
