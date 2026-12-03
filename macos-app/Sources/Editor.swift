import AppKit

final class LibraryEditor: NSWindowController {
    typealias Edit = (inout LauncherLibrary) throws -> Void

    private let read: () -> LauncherLibrary
    private let update: (Edit) throws -> Void
    private let categories = EditorList()
    private let subcategories = EditorList()
    private let cards = EditorList()
    private let categoryName = NSTextField(string: "")
    private let subcategoryName = NSTextField(string: "")
    private let titleField = NSTextField(string: "")
    private let identifier = NSTextField(string: "")
    private let format = NSPopUpButton()
    private let deviceID = NSTextField(string: "")
    private let collapse = NSButton(checkboxWithTitle: "Collapse", target: nil, action: nil)
    private var identifierRow: NSGridRow?
    private var deviceIDRow: NSGridRow?
    private let position = NSPopUpButton()

    init(read: @escaping () -> LauncherLibrary,
         update: @escaping (Edit) throws -> Void) {
        self.read = read
        self.update = update
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 610),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Device Library"
        window.appearance = NSAppearance(named: .darkAqua)
        window.minSize = NSSize(width: 710, height: 550)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        configure()
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func configure() {
        format.addItems(withTitles: DeviceFormat.allCases.map(\.title))
        format.target = self
        format.action = #selector(changeFormat)
        identifier.placeholderString = "Warm Pad"
        position.addItems(withTitles: InsertPosition.allCases.map(\.rawValue))
        position.target = self
        position.action = #selector(changePosition)
        categories.onChange = { [weak self] in self?.refresh(resetChildren: true) }
        subcategories.onChange = { [weak self] in self?.refresh(resetCards: true) }
        cards.onChange = { [weak self] in self?.loadCard() }

        let cardFields = NSGridView(views: [
            [vertical([NSTextField(labelWithString: "Display name"), titleField])],
            [vertical([NSTextField(labelWithString: "Identifier"), identifier])],
            [vertical([NSTextField(labelWithString: "Device ID"), deviceID])],
            [row([NSTextField(labelWithString: "Format"), format])],
            [collapse],
        ])
        identifierRow = cardFields.row(at: 1)
        deviceIDRow = cardFields.row(at: 2)
        cardFields.xPlacement = .fill
        cardFields.rowSpacing = 6
        let cardForm = vertical([
            heading("Devices"),
            cardFields,
            ActionButton("Update Card") { [weak self] in self?.saveCard(replace: true) },
            ActionButton("Add Card") { [weak self] in self?.saveCard(replace: false) },
        ])

        let columns = NSGridView(views: [
            [
                groupForm("Categories", name: categoryName, level: 0),
                groupForm("Subcategories", name: subcategoryName, level: 1),
                cardForm,
            ],
            [categories, subcategories, cards],
            [groupActions(level: 0), groupActions(level: 1), deleteButton(level: 2)],
        ])
        columns.xPlacement = .fill
        columns.yPlacement = .bottom
        columns.row(at: 1).yPlacement = .fill
        columns.rowSpacing = 8
        columns.columnSpacing = 16

        let positionControls = vertical([NSTextField(labelWithString: "Insert position"), position])
        let moveDown = ActionButton("Move Down") { [weak self] in self?.move(level: 2, delta: 1) }
        let cardActions = vertical([
            ActionButton("Move Card…") { [weak self] in self?.moveCardToGroup() },
            ActionButton("Move Up") { [weak self] in self?.move(level: 2, delta: -1) },
            moveDown,
            positionControls,
        ])
        cardActions.setCustomSpacing(20, after: moveDown)

        guard let window else { return }
        let root = EditorContentView()
        window.contentView = root
        for view in [columns, cardActions] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            columns.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            columns.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            columns.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            subcategories.widthAnchor.constraint(equalTo: categories.widthAnchor),
            cards.widthAnchor.constraint(equalTo: categories.widthAnchor, multiplier: 1.5),
            cards.heightAnchor.constraint(greaterThanOrEqualToConstant: 150),
            cardActions.leadingAnchor.constraint(equalTo: columns.trailingAnchor, constant: 16),
            cardActions.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            cardActions.topAnchor.constraint(equalTo: cards.topAnchor),
            cardActions.widthAnchor.constraint(equalToConstant: 106),
        ])
    }

    private func groupForm(_ title: String, name: NSTextField, level: Int) -> NSStackView {
        name.placeholderString = "Name"
        let actions = row([
            ActionButton("Add") { [weak self] in self?.saveGroup(level: level, rename: false) },
            ActionButton("Rename") { [weak self] in self?.saveGroup(level: level, rename: true) },
        ])
        actions.distribution = .fillEqually
        return vertical([heading(title), name, actions])
    }

    private func groupActions(level: Int) -> NSStackView {
        let delete = deleteButton(level: level)
        delete.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return row([
            delete,
            ActionButton("↑") { [weak self] in self?.move(level: level, delta: -1) },
            ActionButton("↓") { [weak self] in self?.move(level: level, delta: 1) },
        ])
    }

    private func deleteButton(level: Int) -> ActionButton {
        ActionButton("Delete") { [weak self] in self?.delete(level: level) }
    }

    private func heading(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        return label
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let view = NSStackView(views: views)
        view.orientation = .horizontal
        view.alignment = .centerY
        view.spacing = 6
        return view
    }

    private func vertical(_ views: [NSView]) -> NSStackView {
        let view = NSStackView(views: views)
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 6
        NSLayoutConstraint.activate(views.map { $0.widthAnchor.constraint(equalTo: view.widthAnchor) })
        return view
    }

    func refresh(resetChildren: Bool = false, resetCards: Bool = false) {
        let library = read()
        categories.setRows(library.categories.map(\.name))
        let category = library.categories[safe: categories.selection]
        categoryName.stringValue = category?.name ?? ""
        let subs = category?.subcategories ?? []
        subcategories.setRows(subs.map(\.name), reset: resetChildren)
        let subcategory = subs[safe: subcategories.selection]
        subcategoryName.stringValue = subcategory?.name ?? ""
        cards.setRows((subcategory?.cards ?? []).map(\.title), reset: resetChildren || resetCards)
        position.selectItem(withTitle: library.position.rawValue)
        loadCard()
    }

    private func loadCard() {
        let card = read().categories[safe: categories.selection]?
            .subcategories[safe: subcategories.selection]?.cards[safe: cards.selection]
        let isPreset = card?.format == .preset
        titleField.stringValue = card?.title ?? ""
        identifier.stringValue = isPreset ? card?.insertionID ?? "" : ""
        format.selectItem(at: DeviceFormat.allCases.firstIndex(of: card?.format ?? .native) ?? 0)
        deviceID.stringValue = isPreset ? "" : card?.deviceID ?? ""
        collapse.state = card?.collapse == true ? .on : .off
        changeFormat()
    }

    @objc private func changeFormat() {
        let isPreset = format.titleOfSelectedItem == DeviceFormat.preset.title
        identifierRow?.isHidden = !isPreset
        deviceIDRow?.isHidden = isPreset
    }

    @objc private func changePosition() {
        guard let title = position.titleOfSelectedItem, let value = InsertPosition(rawValue: title) else { return }
        do {
            try update { $0.position = value }
        } catch {
            position.selectItem(withTitle: read().position.rawValue)
            show(error)
        }
    }

    private func saveGroup(level: Int, rename: Bool) {
        let name = (level == 0 ? categoryName : subcategoryName).stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let category = categories.selection
        let subcategory = subcategories.selection
        do {
            guard !name.isEmpty else { throw LauncherError("Enter a name first.") }
            try validateImageName(name)
            try update { library in
                if level == 0 {
                    if rename, library.categories.indices.contains(category) {
                        library.categories[category].name = name
                    } else if !rename {
                        library.categories.append(Category(name: name))
                    }
                } else {
                    guard library.categories.indices.contains(category) else {
                        throw LauncherError("Select a category first.")
                    }
                    if rename, library.categories[category].subcategories.indices.contains(subcategory) {
                        library.categories[category].subcategories[subcategory].name = name
                    } else if !rename {
                        library.categories[category].subcategories.append(Subcategory(name: name))
                    }
                }
            }
            if !rename {
                if level == 0 {
                    categories.selection = read().categories.count - 1
                } else {
                    subcategories.selection = (read().categories[safe: category]?.subcategories.count ?? 0) - 1
                }
            }
            refresh(resetChildren: !rename && level == 0, resetCards: !rename)
        } catch {
            show(error)
        }
    }

    private func saveCard(replace: Bool) {
        let category = categories.selection
        let subcategory = subcategories.selection
        let selectedCard = cards.selection
        do {
            guard let group = read().categories[safe: category]?.subcategories[safe: subcategory] else {
                throw LauncherError("Select a category and subcategory first.")
            }
            let existing = replace ? group.cards[safe: selectedCard] : nil
            if replace, existing == nil {
                throw LauncherError("Select a device to update.")
            }
            let title = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else {
                throw LauncherError("Enter the display name.")
            }
            if title != existing?.title { try validateImageName(title) }
            let kind = DeviceFormat.allCases[format.indexOfSelectedItem]
            let cardIdentifier: String?
            let id: String?
            if kind == .preset {
                cardIdentifier = try DeviceFormat.presetFilename(for: identifier.stringValue)
                id = nil
            } else {
                cardIdentifier = nil
                let value = deviceID.stringValue
                id = value.isEmpty ? "" : try kind.canonicalID(value)
            }
            let card = DeviceCard(
                id: existing?.id ?? UUID(), title: title, identifier: cardIdentifier,
                format: kind, deviceID: id, image: existing?.image, collapse: collapse.state == .on
            )
            try update { library in
                if replace {
                    library.categories[category].subcategories[subcategory].cards[selectedCard] = card
                } else {
                    library.categories[category].subcategories[subcategory].cards.append(card)
                }
            }
            if !replace { cards.selection = group.cards.count }
            refresh()
        } catch {
            show(error)
        }
    }

    private func validateImageName(_ name: String) throws {
        guard LibraryStore.isValidImageName(name) else {
            throw LauncherError("Names cannot be “.” or “..” or contain a slash, colon, or control character.")
        }
    }

    private func move(level: Int, delta: Int) {
        let indices = [categories.selection, subcategories.selection, cards.selection]
        let from = indices[level]
        let to = from + delta
        guard from >= 0, to >= 0 else { return }
        do {
            var moved = false
            try update { library in
                switch level {
                case 0:
                    moved = swap(&library.categories, from, to)
                case 1:
                    moved = swap(&library.categories[indices[0]].subcategories, from, to)
                default:
                    moved = swap(&library.categories[indices[0]].subcategories[indices[1]].cards, from, to)
                }
            }
            if moved {
                [categories, subcategories, cards][level].selection = to
                refresh()
            }
        } catch {
            show(error)
        }
    }

    private func moveCardToGroup() {
        let library = read()
        let fromCategory = categories.selection
        let fromSubcategory = subcategories.selection
        let fromCard = cards.selection
        guard library.categories[safe: fromCategory]?
            .subcategories[safe: fromSubcategory]?.cards[safe: fromCard] != nil else { return }

        var destinations: [(category: Int, subcategory: Int, label: String)] = []
        for (categoryIndex, category) in library.categories.enumerated() {
            for (subcategoryIndex, group) in category.subcategories.enumerated() {
                if categoryIndex == fromCategory, subcategoryIndex == fromSubcategory { continue }
                destinations.append((categoryIndex, subcategoryIndex, "\(category.name) / \(group.name)"))
            }
        }
        guard !destinations.isEmpty else {
            show(LauncherError("Add another subcategory to move this card."))
            return
        }

        let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        for (index, destination) in destinations.enumerated() {
            menu.menu?.addItem(NSMenuItem(title: destination.label, action: nil, keyEquivalent: ""))
            menu.item(at: index)?.tag = index
        }
        menu.selectItem(at: 0)
        let alert = NSAlert()
        alert.messageText = "Move card to another subcategory"
        alert.accessoryView = menu
        alert.addButton(withTitle: "Move")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn,
              let destination = destinations[safe: menu.selectedTag()] else { return }
        do {
            try update { library in
                let card = library.categories[fromCategory].subcategories[fromSubcategory].cards.remove(at: fromCard)
                library.categories[destination.category].subcategories[destination.subcategory].cards.append(card)
            }
            categories.selection = destination.category
            subcategories.selection = destination.subcategory
            cards.selection = (read().categories[destination.category]
                .subcategories[destination.subcategory].cards.count) - 1
            refresh()
        } catch {
            show(error)
        }
    }

    private func swap<T>(_ items: inout [T], _ from: Int, _ to: Int) -> Bool {
        guard items.indices.contains(from), items.indices.contains(to) else { return false }
        items.swapAt(from, to)
        return true
    }

    private func delete(level: Int) {
        let indices = [categories.selection, subcategories.selection, cards.selection]
        guard indices[level] >= 0 else { return }
        let alert = NSAlert()
        alert.messageText = ["Delete this category and its contents?", "Delete this subcategory and its cards?", "Delete this card?"][level]
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            try update { library in
                switch level {
                case 0: library.categories.remove(at: indices[0])
                case 1: library.categories[indices[0]].subcategories.remove(at: indices[1])
                default: library.categories[indices[0]].subcategories[indices[1]].cards.remove(at: indices[2])
                }
            }
            refresh(resetChildren: level == 0, resetCards: level <= 1)
        } catch {
            show(error)
        }
    }

    private func show(_ error: Error) {
        NSAlert(error: error).runModal()
    }
}

private final class EditorContentView: NSView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers == .command,
              let fieldEditor = window?.firstResponder as? NSTextView,
              fieldEditor.isFieldEditor else {
            return super.performKeyEquivalent(with: event)
        }

        // Accessory apps have no Edit menu to dispatch these standard text actions.
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "a": fieldEditor.selectAll(nil)
        case "c": fieldEditor.copy(nil)
        case "v": fieldEditor.paste(nil)
        case "x": fieldEditor.cut(nil)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

private final class EditorList: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    var onChange: (() -> Void)?
    var selection = -1
    private let table = NSTableView()
    private var rows: [String] = []
    private var updating = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.delegate = self
        table.dataSource = self
        documentView = table
        hasVerticalScroller = true
        borderType = .bezelBorder
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setRows(_ rows: [String], reset: Bool = false) {
        updating = true
        self.rows = rows
        table.reloadData()
        selection = rows.isEmpty ? -1 : (reset ? 0 : min(max(0, selection), rows.count - 1))
        if selection >= 0 {
            table.selectRowIndexes(IndexSet(integer: selection), byExtendingSelection: false)
            table.scrollRowToVisible(selection)
        } else {
            table.deselectAll(nil)
        }
        updating = false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let label = NSTextField(labelWithString: rows[row])
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updating else { return }
        selection = table.selectedRow
        onChange?()
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
