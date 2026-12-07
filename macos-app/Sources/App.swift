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
    private var shortcutsPanel: ShortcutsPanel?
    private var shortcutsTimeout: Timer?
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
    private var deviceCommandTask: Task<Void, Never>?
    private var chainStatusTask: Task<Void, Never>?
    private var chainStartName: String?
    private var chainSecondsRemaining: Int?
    private var chainWaitingPanel: ChainWaitingPanel?
    private var lastChainActivity: Date?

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
        workspace.addObserver(self, selector: #selector(frontApplicationChanged(_:)),
                              name: NSWorkspace.didActivateApplicationNotification, object: nil)
        do {
            activityObservation = try activity.observe { [weak self] in self?.refreshActivity() }
            refreshActivity()
        } catch {
            log(error.localizedDescription, failed: true)
        }

        if let configured = LibraryStore.configured {
            do { try switchLibrary(to: configured) }
            catch { log(error.localizedDescription, failed: true) }
        } else if notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool == true,
                  ProcessInfo.processInfo.environment["DEVICE_LAUNCHER_BACKGROUND_START"] != "1",
                  pendingURLs.isEmpty {
            chooseLibrary()
        }
        ready = true
        let urls = pendingURLs
        pendingURLs.removeAll()
        for url in urls { handle(url) }
        refreshChainStatus()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if ready { handle(url) }
            else { pendingURLs.append(url) }
        }
    }

    private func handle(_ url: URL) {
        guard url.scheme == LauncherCommand.scheme else { return }
        if let command = MixViewToggle(url: url) {
            runMixViewToggle(command)
            return
        }
        switch url.host {
        case "show": showLauncher()
        case "toggle":
            if launcher?.isVisible == true { dismissLauncher() }
            else { showLauncher() }
        case "shortcuts":
            switch url.path {
            case "/show": showShortcuts()
            case "/close": closeShortcuts()
            case "/toggle":
                if shortcutsPanel == nil { showShortcuts() }
                else { closeShortcuts() }
            default: log("Invalid shortcuts URL. Use /show, /close or /toggle.", failed: true)
            }
        case "insert":
            let command: InsertCommand
            do {
                command = try InsertCommand(url: url)
            } catch {
                log(InsertionDiagnosticError.activityMessage(for: error), failed: true)
                return
            }
            guard let store else {
                let error = InsertionDiagnosticError.validation(
                    "Open Device Launcher and choose the Bitwig My Library folder first.",
                    reason: "library_not_configured", target: command.diagnosticTarget
                )
                log(error.activityMessage, failed: true)
                return
            }
            let library = library
            Task {
                do {
                    _ = try await command.run(library: library, store: store) { card, reply in
                        log("\(card.title) · \(reply.activityMessage)", failed: !reply.accepted)
                    }
                } catch {
                    log(InsertionDiagnosticError.activityMessage(for: error), failed: true)
                }
            }
        case "device":
            if let command = ChainCommand(url: url) {
                runChainCommand(command)
                return
            }
            guard let command = DeviceCommand(url: url) else {
                log("Invalid device URL. Use /chain, /chain/cancel, /section/toggle, /set or /toggle.", failed: true)
                return
            }
            runDeviceCommand(command)
        case "mixer":
            log("Invalid mixer URL. Use /sends-returns/toggle.", failed: true)
        default: break
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshActivity()
        menu.removeAllItems()
        addMenuItem("Show Launcher", #selector(showLauncher))
        addMenuItem("Toggle Mix View Devices Section", #selector(toggleDeviceSection))
        addMenuItem("Edit Library…", #selector(showEditor))
        addMenuItem("Choose Bitwig My Library…", #selector(chooseLibrary))
        menu.addItem(.separator())
        for message in recentMessages.prefix(5) {
            let item = NSMenuItem(title: String(message.prefix(160)), action: nil, keyEquivalent: "")
            if message.count > 160 { item.toolTip = message }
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
        refreshChainStatus()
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
        recentMessages = entries.map(\.message)
        if let entry = entries.first(where: { $0.message.hasPrefix("\(ChainCommand.activityName) · ") }),
           entry.timestamp >= sessionStartedAt, entry.timestamp != lastChainActivity {
            lastChainActivity = entry.timestamp
            refreshChainStatus()
        }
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

    private var screenUnderPointer: NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
    }

    @objc private func showLauncher() {
        if store == nil { chooseLibrary() }
        guard store != nil, let screen = screenUnderPointer else { return }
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

    private func showShortcuts() {
        if let shortcutsPanel {
            shortcutsPanel.orderFrontRegardless()
            return
        }
        guard let screen = screenUnderPointer else {
            log("Cannot show Bitwig shortcuts: no display is available.", failed: true)
            return
        }
        guard let url = Bundle.main.url(forResource: "bitwig-shortcuts", withExtension: "png"),
              let image = NSImage(contentsOf: url) else {
            log("Cannot load the bundled bitwig-shortcuts.png.", failed: true)
            return
        }
        let panel = ShortcutsPanel(image: image, screen: screen)
        shortcutsPanel = panel
        panel.orderFrontRegardless()

        let timer = Timer(timeInterval: 5 * 60, target: self, selector: #selector(closeShortcuts(_:)),
                          userInfo: nil, repeats: false)
        shortcutsTimeout = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func closeShortcuts(_ sender: Any? = nil) {
        shortcutsTimeout?.invalidate()
        shortcutsTimeout = nil
        shortcutsPanel?.close()
        shortcutsPanel?.contentView = nil
        shortcutsPanel = nil
    }

    private func insert(_ card: DeviceCard) {
        guard let store else { return }
        let position = library.position
        let mode: InsertionClient.Mode = card.collapse == true ? .collapsed : .standard
        dismissLauncher()
        Task {
            let reply = await InsertionClient.insert(card: card, position: position, store: store, mode: mode)
            log("\(card.title) · \(reply.activityMessage)", failed: !reply.accepted)
        }
    }

    @objc private func toggleDeviceSection() {
        runMixViewToggle(.devices)
    }

    private func runMixViewToggle(_ command: MixViewToggle) {
        let previous = deviceCommandTask
        deviceCommandTask = Task { [weak self] in
            await previous?.value
            let reply = await command.send()
            self?.log("\(command.activityName) · \(reply.message)", failed: !reply.accepted)
        }
    }

    private func runDeviceCommand(_ command: DeviceCommand) {
        let previous = deviceCommandTask
        deviceCommandTask = Task { [weak self] in
            await previous?.value
            do {
                let reply = try await command.send()
                self?.log("\(command.name) · \(reply.message)", failed: !reply.accepted)
            } catch {
                self?.log("\(command.name) · \(error.localizedDescription)", failed: true)
            }
        }
    }

    private func runChainCommand(_ command: ChainCommand) {
        let previous = deviceCommandTask
        deviceCommandTask = Task { [weak self] in
            await previous?.value
            do {
                let reply = try await command.send().result
                self?.log("\(ChainCommand.activityName) · \(reply.message)", failed: !reply.accepted)
            } catch {
                self?.log("\(ChainCommand.activityName) · \(error.localizedDescription)", failed: true)
            }
        }
    }

    private func refreshChainStatus() {
        chainStatusTask?.cancel()
        guard bitwigRunning else {
            chainStartName = nil
            chainSecondsRemaining = nil
            updateChainWaitingPanel()
            return
        }
        chainStatusTask = Task { [weak self] in
            while !Task.isCancelled {
                let reply = try? await ChainCommand.status.send()
                guard !Task.isCancelled, let self else { return }
                guard case let .waiting(waiting)? = reply?.state else {
                    self.chainStartName = nil
                    self.chainSecondsRemaining = nil
                    self.updateChainWaitingPanel()
                    return
                }
                self.chainStartName = waiting.startName
                let millis = waiting.remainingMillis
                let countdown = millis.flatMap { (1...3_000).contains($0) ? $0 : nil }
                self.chainSecondsRemaining = countdown.map { ($0 + 999) / 1_000 }
                self.updateChainWaitingPanel()

                // Refresh at the first countdown tick, then at each displayed second boundary.
                let pollDelay = millis.map { $0 > 3_000 ? min(750, $0 - 3_000) : 750 } ?? 750
                let delay = countdown.map { 1 + ($0 - 1) % 1_000 } ?? pollDelay
                try? await Task.sleep(for: .milliseconds(delay))
            }
        }
    }

    @objc private func frontApplicationChanged(_ notification: Notification) {
        updateChainWaitingPanel()
    }

    private func updateChainWaitingPanel() {
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.bitwigID,
              let chainStartName else {
            chainWaitingPanel?.orderOut(nil)
            return
        }
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main else { return }
        let panel = chainWaitingPanel ?? ChainWaitingPanel()
        chainWaitingPanel = panel
        panel.show(start: chainStartName, secondsRemaining: chainSecondsRemaining, on: screen)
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
