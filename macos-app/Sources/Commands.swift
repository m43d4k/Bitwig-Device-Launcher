import AppKit

struct CommandReply {
    var message: String
    var accepted: Bool
}

private enum ControllerClient {
    static let baseURL = URL(string: "http://127.0.0.1:43187/")!

    struct Response {
        let text: String
        let http: HTTPURLResponse?

        var message: String {
            text.isEmpty ? "The Bitwig extension returned no response text." : text
        }

        func reply(accepting accepts: (String) -> Bool) -> CommandReply {
            CommandReply(message: message, accepted: http?.statusCode == 202 && accepts(text))
        }
    }

    static func post(to url: URL, body: String, headers: [String: String]) async throws -> Response {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("1", forHTTPHeaderField: "X-Bitwig-Device-Launcher")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.httpBody = Data(body.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        return Response(text: text, http: response as? HTTPURLResponse)
    }
}

enum InsertionClient {
    enum Mode: String {
        case standard = "insert"
        case verified = "insert-verified"
        case collapsed = "insert-collapsed"

        var acceptedPrefix: String {
            switch self {
            case .standard: "accepted result_unverified position="
            case .verified: "accepted inserted position="
            case .collapsed: "accepted collapsed position="
            }
        }
    }

    static func insert(
        card: DeviceCard, position: InsertPosition, store: LibraryStore, mode: Mode = .standard,
        baseURL: URL = ControllerClient.baseURL
    ) async -> CommandReply {
        do {
            let id = try card.format.canonicalID(card.insertionID)
            let payload: String
            if card.format == .preset {
                payload = try store.presetURL(named: id).path
            } else {
                payload = id
            }
            let route = baseURL.appendingPathComponent(mode.rawValue, isDirectory: true)
            let response = try await ControllerClient.post(
                to: route.appendingPathComponent(card.format.rawValue),
                body: payload,
                headers: ["X-Bitwig-Device-Launcher-Position": position.rawValue]
            )
            return response.reply { $0.hasPrefix(mode.acceptedPrefix) }
        } catch {
            return CommandReply(message: error.localizedDescription, accepted: false)
        }
    }
}

struct InsertCommand {
    private struct Option {
        let name: String
        let value: String?
        var collapse = false
    }

    private let devices: [(format: DeviceFormat, id: String, collapse: Bool)]
    private let position: InsertPosition?
    private let collapseAll: Bool

    private init?(options: [Option]) {
        var devices: [(format: DeviceFormat, id: String, collapse: Bool)] = []
        var format: DeviceFormat?
        var ids: [(id: String, collapse: Bool)] = []
        var position: InsertPosition?
        var collapseAll = false
        for option in options {
            if option.name == "collapse" {
                guard !collapseAll, option.value == nil else { return nil }
                collapseAll = true
                continue
            }
            guard let value = option.value else { return nil }
            switch option.name {
            case "format":
                guard let next = DeviceFormat(rawValue: value), next != .unassigned else { return nil }
                if let format {
                    guard !ids.isEmpty else { return nil }
                    devices.append(contentsOf: ids.map { (format, $0.id, $0.collapse) })
                    ids.removeAll()
                }
                format = next
            case "device-id":
                ids.append((value, option.collapse))
            case "position":
                guard position == nil, let next = InsertPosition(rawValue: value.capitalized) else { return nil }
                position = next
            default:
                return nil
            }
        }
        guard let format, !ids.isEmpty else { return nil }
        devices.append(contentsOf: ids.map { (format, $0.id, $0.collapse) })
        self.devices = devices
        self.position = position
        self.collapseAll = collapseAll
    }

    init?(arguments: ArraySlice<String>) {
        var remaining = arguments
        var options: [Option] = []
        while let flag = remaining.popFirst() {
            guard flag.hasPrefix("--") else { return nil }
            let option = String(flag.dropFirst(2))
            if option == "collapse" {
                options.append(Option(name: option, value: nil))
                continue
            }
            guard let value = remaining.popFirst(),
                  !["--format", "--device-id", "--position", "--collapse"].contains(value) else { return nil }
            options.append(Option(name: option, value: value))
            if option == "device-id" {
                while let id = remaining.first, !id.hasPrefix("--") {
                    options.append(Option(name: option, value: id))
                    remaining.removeFirst()
                }
            }
        }
        self.init(options: options)
    }

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == LauncherCommand.scheme, components.host == "insert",
              components.percentEncodedPath.isEmpty, components.fragment == nil,
              components.user == nil, components.password == nil, components.port == nil,
              let items = components.percentEncodedQueryItems else { return nil }
        var options: [Option] = []
        var previousIDs: Range<Int>?
        for item in items {
            guard let name = item.name.removingPercentEncoding else { return nil }
            let start = options.count
            switch name {
            case "collapse":
                guard item.value == nil, let previousIDs,
                      !options[previousIDs.lowerBound].collapse else { return nil }
                for index in previousIDs {
                    options[index].collapse = true
                }
            case "device-ids":
                guard let value = item.value, !value.isEmpty else { return nil }
                // Split before decoding so %2C can be part of an individual ID.
                for part in value.split(separator: ",", omittingEmptySubsequences: false) {
                    guard let id = String(part).removingPercentEncoding, !id.isEmpty else { return nil }
                    options.append(Option(name: "device-id", value: id))
                }
                previousIDs = start..<options.count
            default:
                let value = item.value?.removingPercentEncoding
                guard item.value == nil || value != nil else { return nil }
                options.append(Option(name: name, value: value))
                if name == "device-id" {
                    previousIDs = start..<options.count
                } else if name == "format" {
                    previousIDs = nil
                }
            }
        }
        self.init(options: options)
    }

    @MainActor
    func run(
        library: LauncherLibrary, store: LibraryStore, report: (DeviceCard, CommandReply) -> Void
    ) async throws -> Bool {
        let position = position ?? library.position
        let defaultMode: InsertionClient.Mode = devices.count > 1 ? .verified : .standard
        for device in devices {
            let card = try library.registeredCard(format: device.format, id: device.id)
            let mode: InsertionClient.Mode = collapseAll || device.collapse ? .collapsed : defaultMode
            let reply = await InsertionClient.insert(card: card, position: position, store: store, mode: mode)
            report(card, reply)
            guard reply.accepted else { return false }
        }
        return true
    }
}

struct DeviceCommand {
    enum Action: String {
        case set, toggle
    }

    let name: String
    private let action: Action
    private let headers: [String: String]

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == LauncherCommand.scheme, components.host == "device",
              components.percentEncodedPath.hasPrefix("/"),
              let action = Action(rawValue: String(components.percentEncodedPath.dropFirst())),
              components.fragment == nil,
              components.user == nil, components.password == nil, components.port == nil else { return nil }
        self.init(action: action, options: (components.queryItems ?? []).map { ($0.name, $0.value) })
    }

    init?(action: Action, options: [(String, String?)]) {
        var values: [String: String] = [:]
        for (option, value) in options {
            guard ["track", "name", "enabled", "window"].contains(option), let value,
                  values.updateValue(value, forKey: option) == nil else { return nil }
        }
        guard values["track"] == "master", let name = values["name"], !name.isEmpty else { return nil }

        var headers: [String: String] = [:]
        if let enabled = values["enabled"] {
            guard ["on", "off"].contains(enabled) else { return nil }
            headers["X-Bitwig-Device-Launcher-Enabled"] = enabled
        }
        if let window = values["window"] {
            guard ["show", "hide"].contains(window) else { return nil }
            headers["X-Bitwig-Device-Launcher-Window"] = window
        }
        switch action {
        case .set:
            guard !headers.isEmpty else { return nil }
        case .toggle:
            guard headers.isEmpty else { return nil }
        }
        self.name = name
        self.action = action
        self.headers = headers
    }

    func send(baseURL: URL = ControllerClient.baseURL) async throws -> CommandReply {
        let response = try await ControllerClient.post(
            to: baseURL.appendingPathComponent("device/\(action.rawValue)/master"), body: name,
            headers: headers
        )
        return response.reply { $0 == "accepted result_unverified" }
    }
}

enum ChainCommand: String {
    case advance = "chain"
    case cancel = "chain/cancel"
    case status = "chain/status"

    static let activityName = "Chain"

    struct Waiting {
        let startName: String
        let remainingMillis: Int?
    }

    enum State {
        case waiting(Waiting)
        case completed
        case cancelled
        case idle
    }

    struct Reply {
        let message: String
        let state: State?

        var result: CommandReply {
            CommandReply(message: message, accepted: state != nil)
        }
    }

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == LauncherCommand.scheme, components.host == "device",
              components.percentEncodedQuery == nil, components.fragment == nil, components.user == nil,
              components.password == nil, components.port == nil, components.percentEncodedPath.hasPrefix("/"),
              let command = Self(rawValue: String(components.percentEncodedPath.dropFirst())),
              command != .status else { return nil }
        self = command
    }

    func send(baseURL: URL = ControllerClient.baseURL) async throws -> Reply {
        let response = try await ControllerClient.post(
            to: baseURL.appendingPathComponent("device/\(rawValue)"), body: "", headers: [:]
        )
        return Reply(message: response.message, state: state(from: response))
    }

    private func state(from response: ControllerClient.Response) -> State? {
        guard let http = response.http, http.statusCode == 202 else { return nil }
        let text = response.text
        switch self {
        case .advance where text.hasPrefix("accepted chain_completed count="):
            return .completed
        case .cancel where text == "accepted chain_cancelled":
            return .cancelled
        case .status where text == "accepted chain_idle":
            return .idle
        case .advance, .status:
            let waitingPrefix = "accepted chain_waiting "
            guard text.hasPrefix(waitingPrefix) else { return nil }
            let startName = String(text.dropFirst(waitingPrefix.count))
            let remainingMillis = http.value(forHTTPHeaderField: "X-Bitwig-Device-Launcher-Chain-Wait-Ms")
                .flatMap(Int.init)
            return .waiting(Waiting(startName: startName, remainingMillis: remainingMillis))
        case .cancel:
            return nil
        }
    }
}

enum LauncherCommand {
    static let scheme = "bitwig-device-launcher"

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        do {
            if arguments.count == 1, let action = arguments.first, ["show", "toggle"].contains(action) {
                let url = URL(string: "\(scheme)://\(action)")!
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                _ = try await NSWorkspace.shared.open(
                    [url], withApplicationAt: Bundle.main.bundleURL, configuration: configuration
                )
                return 0
            }
            if arguments.first == "device" {
                return try await runDeviceCommand(arguments.dropFirst())
            }
            guard arguments.first == "insert",
                  let command = InsertCommand(arguments: arguments.dropFirst()) else { throw usage }
            guard let store = LibraryStore.configured else {
                throw LauncherError("Open Device Launcher and choose the Bitwig My Library folder first.")
            }
            let accepted = try await command.run(library: store.load(), store: store) { card, reply in
                _ = report(reply, for: card.title)
            }
            return accepted ? 0 : 1
        } catch {
            if let command = arguments.first, ["insert", "device"].contains(command) {
                publish(message: error.localizedDescription, accepted: false)
            }
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private static func runDeviceCommand(_ arguments: ArraySlice<String>) async throws -> Int32 {
        if arguments.first == "chain" {
            let command: ChainCommand
            switch Array(arguments.dropFirst()) {
            case []: command = .advance
            case ["cancel"]: command = .cancel
            default: throw usage
            }
            do {
                let reply = try await command.send()
                if case .waiting? = reply.state {
                    try await openChainDisplay()
                }
                return report(reply.result, for: ChainCommand.activityName)
            } catch {
                return report(CommandReply(message: error.localizedDescription, accepted: false),
                              for: ChainCommand.activityName)
            }
        }
        guard let commandName = arguments.first, let action = DeviceCommand.Action(rawValue: commandName) else {
            throw usage
        }
        var pairs = arguments.dropFirst().makeIterator()
        var options: [(String, String?)] = []
        while let flag = pairs.next() {
            guard flag.hasPrefix("--"), let value = pairs.next() else { throw usage }
            options.append((String(flag.dropFirst(2)), value))
        }
        guard let command = DeviceCommand(action: action, options: options) else { throw usage }
        return report(try await command.send(), for: command.name)
    }

    private static func openChainDisplay() async throws {
        guard let bundleID = Bundle.main.bundleIdentifier,
              !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                  .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                      && !$0.isTerminated }) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.environment = ["DEVICE_LAUNCHER_BACKGROUND_START": "1"]
        _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
    }

    private static func report(_ reply: CommandReply, for name: String) -> Int32 {
        publish(message: "\(name) · \(reply.message)", accepted: reply.accepted)
        print(reply.message)
        return reply.accepted ? 0 : 1
    }

    private static func publish(message: String, accepted: Bool) {
        do {
            try ActivityLog().append(ActivityEntry(message: message, failed: !accepted))
        } catch {
            FileHandle.standardError.write(Data("Activity log: \(error.localizedDescription)\n".utf8))
        }
    }

    private static var usage: LauncherError {
        LauncherError("""
            Usage: DeviceLauncher show | toggle
                   DeviceLauncher insert [--position <end|right>] [--collapse] --format <bitwig-native|vst3|clap|vst2|bitwig-preset> --device-id <ID or .bwpreset filename> [<ID> ...]
                   Repeat --format before the next IDs to change formats.
                   DeviceLauncher device set --track master --name <display name> [--enabled <on|off>] [--window <show|hide>]
                   Specify at least one of --enabled or --window.
                   DeviceLauncher device toggle --track master --name <display name>
                   DeviceLauncher device chain [cancel]
            """)
    }
}
