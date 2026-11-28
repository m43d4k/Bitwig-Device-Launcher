import AppKit

final class LauncherSettingsView: NSView {
    private struct Control {
        let field: LauncherLayout.Field
        let slider: NSSlider
        let value: NSTextField
    }

    private(set) var layoutValue: LauncherLayout
    var onPreview: ((LauncherLayout) -> Void)?
    var onWindowPreview: ((LauncherLayout) -> Void)?
    var onApply: ((LauncherLayout) -> Void)?
    var onCancel: (() -> Void)?

    private let fullScreen = NSButton(checkboxWithTitle: "Full screen", target: nil, action: nil)
    private let status = NSTextField(labelWithString: "")
    private var windowControls: [Control] = []
    private var controls: [Control] = []

    init(layout: LauncherLayout) {
        layoutValue = layout
        super.init(frame: .zero)

        fullScreen.target = self
        fullScreen.action = #selector(toggleFullScreen)
        let tabs = NSTabView()
        windowControls = makeControls(LauncherLayout.windowFields, movesWindow: true)
        let tabControls = makeControls(LauncherLayout.tabFields)
        let cardControls = makeControls(LauncherLayout.cardFields)
        controls = windowControls + tabControls + cardControls

        tabs.addTabViewItem(pane("Window", controls: windowControls, header: fullScreen))
        tabs.addTabViewItem(pane("Tabs", controls: tabControls))
        tabs.addTabViewItem(pane("Cards", controls: cardControls))

        status.textColor = .systemRed
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [
            status,
            ActionButton("Reset") { [weak self] in self?.reset() },
            ActionButton("Cancel") { [weak self] in self?.onCancel?() },
            ActionButton("Apply") { [weak self] in
                guard let self else { return }
                self.onApply?(self.layoutValue)
            },
        ])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 6
        for view in [tabs, actions] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            tabs.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            tabs.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            tabs.bottomAnchor.constraint(equalTo: actions.topAnchor, constant: -4),
            actions.leadingAnchor.constraint(equalTo: tabs.leadingAnchor),
            actions.trailingAnchor.constraint(equalTo: tabs.trailingAnchor),
            actions.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
        refreshControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func showError(_ error: Error) {
        status.stringValue = error.localizedDescription
        status.toolTip = error.localizedDescription
    }

    private func makeControls(_ fields: [LauncherLayout.Field], movesWindow: Bool = false) -> [Control] {
        fields.map { field in
            let slider: NSSlider = movesWindow ? WindowLayoutSlider() : NSSlider()
            slider.maxValue = Double(field.range.upperBound)
            slider.minValue = Double(field.range.lowerBound)
            slider.target = self
            slider.action = #selector(changeSlider(_:))
            slider.controlSize = .small
            slider.isContinuous = true
            slider.altIncrementValue = 1
            slider.setAccessibilityLabel(field.title)
            let value = NSTextField(labelWithString: "")
            value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            value.alignment = .right
            value.widthAnchor.constraint(greaterThanOrEqualToConstant: 43).isActive = true
            return Control(field: field, slider: slider, value: value)
        }
    }

    private func pane(_ title: String, controls: [Control], header: NSView? = nil) -> NSTabViewItem {
        var rows: [[NSView]] = controls.map { control in
            [NSTextField(labelWithString: control.field.title), control.slider, control.value]
        }
        if let header { rows.insert([header, NSGridCell.emptyContentView, NSGridCell.emptyContentView], at: 0) }

        let grid = NSGridView(views: rows)
        grid.column(at: 1).xPlacement = .fill
        grid.rowSpacing = 5
        grid.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: root.topAnchor, constant: 7),
            grid.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            grid.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
        ])
        let item = NSTabViewItem(identifier: title)
        item.label = title
        item.view = root
        return item
    }

    private func refreshControls() {
        fullScreen.state = layoutValue.fullScreen ? .on : .off
        for control in controls {
            control.slider.integerValue = layoutValue[keyPath: control.field.key]
            refreshValue(control)
        }
        for control in windowControls {
            control.slider.isEnabled = !layoutValue.fullScreen
        }
    }

    private func refreshValue(_ control: Control) {
        let value = layoutValue[keyPath: control.field.key]
        control.value.stringValue = "\(value)\(control.field.unit)"
    }

    @objc private func toggleFullScreen() {
        layoutValue.fullScreen = fullScreen.state == .on
        refreshControls()
        onWindowPreview?(layoutValue)
    }

    @objc private func changeSlider(_ sender: NSSlider) {
        guard let control = controls.first(where: { $0.slider === sender }) else { return }
        let value = sender.integerValue
        guard value != layoutValue[keyPath: control.field.key] else { return }
        layoutValue[keyPath: control.field.key] = value
        refreshValue(control)
        if windowControls.contains(where: { $0.slider === sender }) {
            onWindowPreview?(layoutValue)
        } else {
            onPreview?(layoutValue)
        }
    }

    private func reset() {
        layoutValue = LauncherLayout()
        refreshControls()
        onWindowPreview?(layoutValue)
        onPreview?(layoutValue)
    }
}

private final class WindowLayoutSlider: NSSlider {
    private var drag: (screenX: CGFloat, width: CGFloat, fraction: Double)?

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window, let sliderCell = cell as? NSSliderCell else {
            super.mouseDown(with: event)
            return
        }

        let knob = sliderCell.knobRect(flipped: isFlipped)
        let point = convert(event.locationInWindow, from: nil)
        let width = max(1, bounds.width - knob.width)
        let fraction = knob.contains(point)
            ? (doubleValue - minValue) / (maxValue - minValue)
            : Double((point.x - bounds.minX - knob.width / 2) / width)
        let screenX = window.convertPoint(toScreen: event.locationInWindow).x

        // Hold the screen-coordinate scale fixed while the window moves under the pointer.
        drag = (screenX, width, fraction)
        updateValue(at: screenX)
    }

    override func mouseDragged(with event: NSEvent) {
        if drag != nil { updateValue(at: NSEvent.mouseLocation.x) }
        else { super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        if drag != nil { drag = nil }
        else { super.mouseUp(with: event) }
    }

    private func updateValue(at screenX: CGFloat) {
        guard let drag, window != nil else { return }
        let fraction = drag.fraction + Double((screenX - drag.screenX) / drag.width)
        let value = (minValue + min(max(0, fraction), 1) * (maxValue - minValue)).rounded()
        guard value != doubleValue else { return }
        doubleValue = value
        sendAction(action, to: target)
    }
}
