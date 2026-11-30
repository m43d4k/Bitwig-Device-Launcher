import AppKit
import ImageIO

private let accent = NSColor(srgbRed: 1, green: 0.55, blue: 0.73, alpha: 1)
private let backdrop = NSColor(srgbRed: 0.17, green: 0.18, blue: 0.21, alpha: 1)
private let tileColor = NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 1)

final class ActionButton: NSButton {
    private let actionHandler: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        actionHandler = action
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        target = self
        self.action = #selector(pressed)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func pressed() { actionHandler() }
}

final class LauncherPanel: NSPanel, NSWindowDelegate {
    var onDismiss: (() -> Void)?
    var onInsert: ((DeviceCard) -> Void)?
    var onSaveLayout: ((LauncherLayout) throws -> Void)?

    private let flow = LauncherFlow()
    private let canvas = LauncherCanvas()
    private var targetScreen: NSScreen?
    private var tabs: [(button: ActionButton, selected: Bool)] = []
    private var cards: [ActionButton] = []
    private var library = LauncherLibrary()
    private var store: LibraryStore?
    private var categoryID: UUID?
    private var subcategoryID: UUID?

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        title = "Device Launcher"
        level = .statusBar
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)
        delegate = self
        canvas.scroll.documentView = flow
        canvas.settingsButton.target = self
        canvas.settingsButton.action = #selector(toggleSettings)
        contentView = canvas
    }

    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onDismiss?() }

    func windowDidResignKey(_ notification: Notification) {
        if isVisible { orderOut(nil) }
        closeSettings()
    }

    func prepareToShow(on screen: NSScreen) {
        targetScreen = screen
        rebuild()
        applyWindowLayout(canvas.settings?.layoutValue ?? library.layout)
    }

    private func applyWindowLayout(_ layout: LauncherLayout) {
        guard let screen = targetScreen else { return }
        canvas.screenInsets = layout.fullScreen ? screen.safeAreaInsets : NSEdgeInsets()
        hasShadow = !layout.fullScreen
        let windowFrame = layout.frame(screen: screen.frame, visible: screen.visibleFrame)
        if windowFrame != frame { setFrame(windowFrame, display: isVisible) }
    }

    @objc private func toggleSettings() {
        if canvas.settings != nil {
            closeSettings()
            return
        }

        let settings = LauncherSettingsView(layout: library.layout)
        settings.onPreview = { [weak self] layout in self?.applyFlowLayout(layout) }
        settings.onWindowPreview = { [weak self] layout in self?.applyWindowLayout(layout) }
        settings.onCancel = { [weak self] in self?.closeSettings() }
        settings.onApply = { [weak self, weak settings] layout in
            guard let self else { return }
            do {
                try self.onSaveLayout?(layout)
                self.closeSettings()
            } catch {
                settings?.showError(error)
            }
        }
        canvas.setSettings(settings)
    }

    private func closeSettings() {
        guard canvas.settings != nil else { return }
        canvas.setSettings(nil)
        let savedLayout = library.layout
        if isVisible { applyWindowLayout(savedLayout) }
        applyFlowLayout(savedLayout)
    }

    func prepare(library: LauncherLibrary, store: LibraryStore?) {
        self.library = library
        self.store = store
        if isVisible { rebuild() }
    }

    private func rebuild() {
        let category = library.categories.first(where: { $0.id == categoryID }) ?? library.categories.first
        categoryID = category?.id
        let subs = category?.subcategories ?? []
        let subcategory = subs.first(where: { $0.id == subcategoryID }) ?? subs.first
        subcategoryID = subcategory?.id

        let categoryButtons = library.categories.map { item in
            tab(item.name, selected: item.id == categoryID) { [weak self] in
                self?.categoryID = item.id
                self?.subcategoryID = nil
                self?.rebuild()
            }
        }
        let subcategoryButtons = subs.map { item in
            tab(item.name, selected: item.id == subcategoryID) { [weak self] in
                self?.subcategoryID = item.id
                self?.rebuild()
            }
        }
        tabs = categoryButtons + subcategoryButtons
        if let category, let subcategory {
            cards = subcategory.cards.map { makeCard($0, category: category.name, subcategory: subcategory.name) }
        } else {
            cards = []
        }
        let body: [NSView] = cards.isEmpty ? [
            NSTextField(labelWithString: "Add devices from the menu bar’s Edit Library… item.")
        ] : cards
        let layout = canvas.settings?.layoutValue ?? library.layout
        sizeSections(for: layout)
        flow.setSections([categoryButtons.map(\.button), subcategoryButtons.map(\.button), body], layout: layout)
    }

    private func tab(
        _ title: String, selected: Bool, action: @escaping () -> Void
    ) -> (button: ActionButton, selected: Bool) {
        let button = ActionButton(title, action: action)
        button.isBordered = false
        style(button, background: selected ? accent : tileColor)
        button.setAccessibilityLabel(title)
        button.setAccessibilityValue(selected ? "Selected" : "")
        return (button, selected)
    }

    private func makeCard(_ card: DeviceCard, category: String, subcategory: String) -> ActionButton {
        let button = ActionButton(card.title) { [weak self] in self?.onInsert?(card) }
        button.isBordered = false
        button.imagePosition = .imageAbove
        button.imageScaling = .scaleProportionallyDown
        style(button, background: tileColor)
        styleTitle(button, title: card.title, color: .white, size: 12)
        button.setAccessibilityLabel(card.title)
        button.toolTip = card.identifier
        let url = store?.imageURL(for: card, category: category, subcategory: subcategory)
        let scale = targetScreen?.backingScaleFactor ?? backingScaleFactor
        if let url, let image = LauncherCardImage.load(from: url, backingScale: scale) {
            button.image = image
            button.setButtonType(.momentaryChange)
        }
        return button
    }

    private func applyFlowLayout(_ layout: LauncherLayout) {
        sizeSections(for: layout)
        flow.apply(layout)
    }

    private func sizeSections(for layout: LauncherLayout) {
        let tabSize = CGFloat(layout.tabSize)
        for (button, selected) in tabs {
            styleTitle(button, title: button.title, color: selected ? .black : .white, size: tabSize)
            button.setFrameSize(NSSize(width: max(58, button.fittingSize.width + 24), height: tabSize + 14))
        }

        let imageHeight = CGFloat(layout.imageHeight)
        for button in cards {
            var width = max(96, imageHeight + 20)
            if let image = button.image {
                let imageWidth = image.size.width / image.size.height * imageHeight
                if image.size.height != imageHeight {
                    image.size = NSSize(width: imageWidth, height: imageHeight)
                }
                width = max(96, imageWidth + 12)
            }
            button.setFrameSize(NSSize(width: width, height: imageHeight + 32))
        }

        canvas.topMargin = CGFloat(layout.safeTop)
        canvas.bottomMargin = CGFloat(layout.safeBottom)
        canvas.needsLayout = true
    }

    private func style(_ button: NSButton, background: NSColor) {
        button.wantsLayer = true
        button.layer?.backgroundColor = background.cgColor
        button.layer?.cornerRadius = 5
    }

    private func styleTitle(_ button: NSButton, title: String, color: NSColor, size: CGFloat) {
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: color, .font: NSFont.systemFont(ofSize: size, weight: .medium),
        ])
    }
}

enum LauncherCardImage {
    static func load(from url: URL, backingScale: CGFloat) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int, pixelWidth > 0,
              let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int, pixelHeight > 0 else { return nil }

        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotatesImage = (5...8).contains(orientation)
        let width = CGFloat(rotatesImage ? pixelHeight : pixelWidth)
        let height = CGFloat(rotatesImage ? pixelWidth : pixelHeight)
        // Keep enough pixels for the largest live preview at the target screen's scale.
        let maximumHeight = CGFloat(LauncherLayout.imageHeightRange.upperBound) * backingScale
        let scale = min(1, maximumHeight / height)
        let maximumDimension = max(1, Int(ceil(max(width, height) * scale)))
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumDimension,
        ] as CFDictionary
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return NSImage(cgImage: thumbnail, size: NSSize(width: width, height: height))
    }
}

private final class LauncherCanvas: NSView {
    let scroll = LauncherScrollView()
    let settingsButton = NSButton()
    private(set) var settings: LauncherSettingsView?
    var topMargin: CGFloat = 0
    var bottomMargin: CGFloat = 0
    var screenInsets = NSEdgeInsets() {
        didSet { needsLayout = true }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = backdrop.cgColor
        scroll.automaticallyAdjustsContentInsets = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = backdrop
        addSubview(scroll)

        settingsButton.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Layout settings")
        settingsButton.bezelStyle = .rounded
        settingsButton.toolTip = "Layout settings"
        settingsButton.setAccessibilityLabel("Layout settings")
        addSubview(settingsButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func setSettings(_ settings: LauncherSettingsView?) {
        self.settings?.removeFromSuperview()
        self.settings = settings
        if let settings { addSubview(settings) }
        settingsButton.setAccessibilityValue(settings == nil ? "Closed" : "Open")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let toolbarHeight: CGFloat = 34
        let availableHeight = max(0, bounds.height - screenInsets.top - screenInsets.bottom)
        let settingsHeight = settings == nil ? 0 : min(208, max(0, availableHeight - toolbarHeight))
        let roomForMargins = max(0, availableHeight - toolbarHeight - settingsHeight - 48)
        let marginScale = min(1, roomForMargins / max(1, topMargin + bottomMargin))
        let left = screenInsets.left
        let top = screenInsets.top + topMargin * marginScale
        let bottom = bounds.height - screenInsets.bottom - bottomMargin * marginScale
        let width = max(0, bounds.width - left - screenInsets.right)
        let scrollTop = top + toolbarHeight
        let scrollBottom = bottom - settingsHeight

        settingsButton.frame = NSRect(x: left + 16, y: top + 4, width: 32, height: 26)
        scroll.frame = NSRect(x: left, y: scrollTop, width: width, height: max(0, scrollBottom - scrollTop))
        settings?.frame = NSRect(x: left, y: scrollBottom, width: width, height: settingsHeight)
    }
}

private final class LauncherScrollView: NSScrollView {
    override func layout() {
        super.layout()
        (documentView as? LauncherFlow)?.arrange(width: contentSize.width)
    }
}

private final class LauncherFlow: NSView {
    private var sections: [[NSView]] = []
    private var layoutValue = LauncherLayout()
    private var arrangedWidth: CGFloat?
    override var isFlipped: Bool { true }

    func setSections(_ sections: [[NSView]], layout: LauncherLayout) {
        subviews.forEach { $0.removeFromSuperview() }
        self.sections = sections
        layoutValue = layout
        for view in sections.joined() {
            if view.frame.width == 0 { view.frame.size = view.fittingSize }
            addSubview(view)
        }
        arrangedWidth = nil
        arrange(width: enclosingScrollView?.contentSize.width ?? bounds.width)
        scroll(.zero)
    }

    func apply(_ layout: LauncherLayout) {
        layoutValue = layout
        arrangedWidth = nil
        arrange(width: enclosingScrollView?.contentSize.width ?? bounds.width)
    }

    func arrange(width: CGFloat) {
        guard width > 0, width != arrangedWidth else { return }
        arrangedWidth = width
        let horizontalSpacing: CGFloat = 8
        var y = CGFloat(16 + layoutValue.tabY)
        var sectionSpacing: CGFloat = 0
        var documentWidth = width
        for (index, section) in sections.enumerated() where !section.isEmpty {
            let isCards = index == 2
            let desiredMargin = isCards ? layoutValue.cardMargin : layoutValue.tabMargin
            let margin = min(CGFloat(desiredMargin), max(0, (width - 80) / 2))
            y += isCards ? max(0, sectionSpacing + CGFloat(layoutValue.cardsY)) : sectionSpacing
            let availableWidth = width - 2 * margin
            let centersRows = !(section.first is NSTextField)
            var rowStart = section.startIndex
            var rowWidth: CGFloat = 0
            var rowHeight: CGFloat = 0

            func placeRow(_ row: ArraySlice<NSView>) {
                var x = margin
                if centersRows {
                    x += max(0, (availableWidth - rowWidth) / 2)
                }
                for view in row {
                    view.setFrameOrigin(NSPoint(x: x, y: y))
                    x += view.frame.width + horizontalSpacing
                }
                documentWidth = max(documentWidth, rowWidth + 2 * margin)
            }

            for itemIndex in section.indices {
                let view = section[itemIndex]
                let itemWidth = view.frame.width
                if itemIndex > rowStart, rowWidth + horizontalSpacing + itemWidth > availableWidth {
                    placeRow(section[rowStart..<itemIndex])
                    y += rowHeight + horizontalSpacing
                    rowStart = itemIndex
                    rowWidth = 0
                    rowHeight = 0
                }
                rowWidth += itemIndex == rowStart ? itemWidth : horizontalSpacing + itemWidth
                rowHeight = max(rowHeight, view.frame.height)
            }
            placeRow(section[rowStart...])
            y += rowHeight
            sectionSpacing = 14
        }
        let size = NSSize(width: documentWidth, height: y + 14)
        if frame.size != size { setFrameSize(size) }
    }
}
