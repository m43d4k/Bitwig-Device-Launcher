import AppKit

@main
struct DeviceLauncherApp {
    @MainActor
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst().drop(while: { $0.hasPrefix("-psn_") }))
        if !arguments.isEmpty {
            exit(await LauncherCommand.run(arguments))
        }
        let app = NSApplication.shared
        let delegate = LauncherAppDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
private final class LauncherAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let bitwigID = "com.bitwig.studio"
    private let menu = NSMenu()
    private var statusItem: NSStatusItem?
    private var launcher: LauncherPanel?
    private var editor: LibraryEditor?
    private var library = LauncherLibrary()
    private var store: LibraryStore?
    private let activity = ActivityLog()
    private let sessionStartedAt = Date()
    private var activityObservation: DispatchSourceFileSystemObject?
    private var recentMessages: [String] = []
    private var bitwigRunning = false
    private var insertionFailed = false
    private var ready = false
    private var pendingURLs: [URL] = []
    private var deviceSetTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        bitwigRunning = bitwig != nil
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.statusItem = statusItem
        statusItem.menu = menu
        menu.delegate = self
        updateIcon()

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(bitwigChanged(_:)),
                              name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(bitwigChanged(_:)),
                              name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        do {
            activityObservation = try activity.observe { [weak self] in self?.refreshActivity() }
            refreshActivity()
        } catch {
            log(error.localizedDescription, failed: true)
        }

        if let configured = LibraryStore.configured {
            do { try switchLibrary(to: configured) }
            catch { log(error.localizedDescription, failed: true) }
        } else {
            chooseLibrary()
        }
        ready = true
        let urls = pendingURLs
        pendingURLs.removeAll()
        for url in urls { handle(url) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if ready { handle(url) }
            else { pendingURLs.append(url) }
        }
    }

    private func handle(_ url: URL) {
        guard url.scheme == LauncherCommand.scheme else { return }
        switch url.host {
        case "show": showLauncher()
        case "toggle":
            if launcher?.isVisible == true { dismissLauncher() }
            else { showLauncher() }
        case "insert":
            guard let command = InsertCommand(url: url) else {
                log("Invalid insert URL. Specify format and device-id.", failed: true)
                return
            }
            guard store != nil else {
                log("Open Device Launcher and choose the Bitwig My Library folder first.", failed: true)
                return
            }
            do {
                let card = try library.registeredCard(format: command.format, id: command.id)
                insert(card, dismissingLauncher: false)
            } catch {
                log(error.localizedDescription, failed: true)
            }
        case "device":
            guard let command = DeviceSetCommand(url: url) else {
                log("Invalid device set URL. Specify track=master, name, and enabled or window.", failed: true)
                return
            }
            setDevice(command)
        default: break
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshActivity()
        menu.removeAllItems()
        addMenuItem("Show Launcher", #selector(showLauncher))
        addMenuItem("Edit Library…", #selector(showEditor))
        addMenuItem("Choose Bitwig My Library…", #selector(chooseLibrary))
        menu.addItem(.separator())
        for message in recentMessages.prefix(5) {
            let item = NSMenuItem(title: message, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        if !recentMessages.isEmpty { menu.addItem(.separator()) }
        addMenuItem("Quit Device Launcher", #selector(quit))
    }

    private func addMenuItem(_ title: String, _ action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    @objc private func quit() { NSApp.terminate(self) }

    private var bitwig: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bitwigID)
            .first { !$0.isTerminated }
    }

    @objc private func bitwigChanged(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == Self.bitwigID else { return }
        bitwigRunning = notification.name == NSWorkspace.didLaunchApplicationNotification
        log(bitwigRunning ? "Bitwig Studio started." : "Bitwig Studio closed.", failed: false)
    }

    private func updateIcon() {
        let symbol = insertionFailed ? "exclamationmark.triangle" : "books.vertical"
        let description = insertionFailed ? "Device Launcher, error" : "Device Launcher"
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        statusItem?.button?.toolTip = bitwigRunning ? "Device Launcher" : "Device Launcher — Bitwig is closed"
    }

    private func log(_ message: String, failed: Bool) {
        do {
            try activity.append(ActivityEntry(message: message, failed: failed))
            refreshActivity()
        } catch {
            recentMessages.insert(message, at: 0)
            if recentMessages.count > 5 { recentMessages.removeLast() }
            insertionFailed = true
            updateIcon()
        }
    }

    private func refreshActivity() {
        guard let entries = try? activity.recent(), let latest = entries.first else { return }
        recentMessages = entries.map { String($0.message.prefix(160)) }
        guard latest.timestamp >= sessionStartedAt else { return }
        insertionFailed = latest.failed
        updateIcon()
    }

    private func switchLibrary(to store: LibraryStore) throws {
        let loaded = try store.load()
        self.store = store
        library = loaded
        launcher?.prepare(library: loaded, store: store)
        editor?.refresh(resetChildren: true)
    }

    @objc private func chooseLibrary() {
        let panel = NSOpenPanel()
        panel.title = "Choose Bitwig My Library"
        panel.message = "Select the My Library folder shown in Bitwig Studio’s Locations settings."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = store?.myLibrary
        NSApp.activate()
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let selectedStore = LibraryStore(myLibrary: folder)
        do {
            try switchLibrary(to: selectedStore)
            UserDefaults.standard.set(folder.path, forKey: LibraryStore.libraryPathKey)
        } catch {
            log(error.localizedDescription, failed: true)
            NSAlert(error: error).runModal()
        }
    }

    @objc private func showLauncher() {
        if store == nil { chooseLibrary() }
        guard store != nil else { return }
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else {
            return
        }
        if launcher == nil {
            let panel = LauncherPanel()
            panel.onDismiss = { [weak self] in self?.dismissLauncher() }
            panel.onInsert = { [weak self] card in self?.insert(card) }
            panel.onSaveLayout = { [weak self] layout in
                try self?.updateLibrary { $0.launcherLayout = layout }
            }
            panel.prepare(library: library, store: store)
            launcher = panel
        }
        launcher?.prepareToShow(on: screen)
        launcher?.orderFrontRegardless()
        launcher?.makeKey()
    }

    private func dismissLauncher() {
        launcher?.orderOut(self)
        if let bitwig, !bitwig.isActive {
            NSApp.yieldActivation(to: bitwig)
            _ = bitwig.activate(from: .current, options: [])
        }
    }

    private func insert(_ card: DeviceCard, dismissingLauncher: Bool = true) {
        guard let store else { return }
        let position = library.position
        if dismissingLauncher { dismissLauncher() }
        Task {
            guard let reply = await InsertionClient.insert(card: card, position: position, store: store) else { return }
            log("\(card.title) · \(reply.message)", failed: !reply.accepted)
        }
    }

    private func setDevice(_ command: DeviceSetCommand) {
        let previous = deviceSetTask
        deviceSetTask = Task { [weak self] in
            await previous?.value
            do {
                let reply = try await command.send()
                self?.log("\(command.name) · \(reply.message)", failed: !reply.accepted)
            } catch {
                self?.log("\(command.name) · \(error.localizedDescription)", failed: true)
            }
        }
    }

    @objc private func showEditor() {
        if store == nil { chooseLibrary() }
        guard store != nil else { return }
        launcher?.orderOut(self)
        if editor == nil {
            editor = LibraryEditor(
                read: { [weak self] in self?.library ?? LauncherLibrary() },
                update: { [weak self] edit in try self?.updateLibrary(edit) }
            )
        }
        editor?.refresh()
        NSApp.activate()
        editor?.showWindow(self)
        editor?.window?.makeKeyAndOrderFront(self)
    }

    private func updateLibrary(_ edit: LibraryEditor.Edit) throws {
        guard let store else { throw LauncherError("Choose Bitwig My Library first.") }
        var changed = library
        try edit(&changed)
        try store.save(changed)
        library = changed
        launcher?.prepare(library: library, store: store)
    }
}
