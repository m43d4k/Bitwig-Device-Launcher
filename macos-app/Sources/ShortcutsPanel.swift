import AppKit

final class ShortcutsPanel: NSPanel {
    init(image: NSImage, screen: NSScreen) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "Bitwig Shortcuts"
        level = .statusBar
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        hasShadow = false
        backgroundColor = .black
        setFrame(screen.frame, display: false)

        let content = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        let insets = screen.safeAreaInsets
        let imageView = NSImageView(frame: NSRect(
            x: insets.left, y: insets.bottom,
            width: content.bounds.width - insets.left - insets.right,
            height: content.bounds.height - insets.top - insets.bottom
        ))
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.autoresizingMask = [.width, .height]
        content.addSubview(imageView)
        contentView = content
    }

    override var canBecomeKey: Bool { false }
}
