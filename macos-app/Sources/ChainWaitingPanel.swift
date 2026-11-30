import AppKit

final class ChainWaitingPanel: NSPanel {
    private let heading = NSTextField(labelWithString: "Waiting for the last device")
    private let startLabel = NSTextField(labelWithString: "")

    init() {
        let size = NSSize(width: 380, height: 80)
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
        background.layer?.backgroundColor = NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.98).cgColor
        background.layer?.cornerRadius = 12
        background.layer?.borderWidth = 1
        background.layer?.borderColor = NSColor(white: 1, alpha: 0.24).cgColor
        contentView = background

        heading.font = .systemFont(ofSize: 18, weight: .semibold)
        heading.textColor = .white
        startLabel.font = .systemFont(ofSize: 13, weight: .medium)
        startLabel.textColor = NSColor(srgbRed: 1, green: 0.70, blue: 0.83, alpha: 1)
        startLabel.lineBreakMode = .byTruncatingTail

        for label in [heading, startLabel] {
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 16),
                label.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -16)
            ])
        }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: background.topAnchor, constant: 17),
            startLabel.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 6)
        ])
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(start: String, secondsRemaining: Int?, on screen: NSScreen) {
        let startingDevice = "Starting at \(start)"
        if startLabel.stringValue != startingDevice { startLabel.stringValue = startingDevice }
        let title = secondsRemaining.map { "Waiting for the last device · \($0)s left" } ?? "Waiting for the last device"
        if heading.stringValue != title { heading.stringValue = title }
        if !isVisible {
            let visible = screen.visibleFrame
            setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2))
            orderFrontRegardless()
        }
    }
}
