import AppKit

struct CommandReply {
    var message: String
    var accepted: Bool
    var insertionDiagnostic: InsertionDiagnostic? = nil

    var activityMessage: String {
        insertionDiagnostic.map { "\(message) · \($0.description)" } ?? message
    }
}

struct InsertionDiagnostic {
    let details: String
    let target: String

    var description: String { "\(details) target=\(target)" }

    init(details: String, target: String) {
        self.details = details
        self.target = target
    }

    init(stage: String, reason: String, requested: String, confirmed: String, target: String) {
        self.init(details: "stage=\(stage) reason=\(reason) request_sent=\(requested) confirmed_insertions=\(confirmed)",
                  target: target)
    }

    static func validation(reason: String, target: String) -> Self {
        Self(stage: "validation", reason: reason, requested: "no", confirmed: "0", target: target)
    }

    static func unknown(stage: String, reason: String, target: String) -> Self {
        Self(stage: stage, reason: reason, requested: "unknown", confirmed: "unknown", target: target)
    }

    static func communication(_ error: Error, target: String) -> Self {
        let reason = (error as? URLError)?.code == .timedOut ? "communication_timeout" : "communication_failed"
        return unknown(stage: "communication", reason: reason, target: target)
    }
}

struct InsertionDiagnosticError: LocalizedError {
    let message: String
    let diagnostic: InsertionDiagnostic

    var errorDescription: String? { message }
    var activityMessage: String { "\(message) · \(diagnostic.description)" }

    static func validation(_ message: String, reason: String, target: String) -> Self {
        Self(message: message, diagnostic: .validation(reason: reason, target: target))
    }

    static func activityMessage(for error: Error) -> String {
        (error as? Self)?.activityMessage ?? error.localizedDescription
    }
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

    static func post(
        to url: URL, body: String, headers: [String: String], timeout: TimeInterval = 5
    ) async throws -> Response {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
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
    private static func headers(position: InsertPosition) -> [String: String] {
        [
            "X-Bitwig-Device-Launcher-Position": position.rawValue,
            "X-Bitwig-Device-Launcher-Insertion-Diagnostics": "1"
        ]
    }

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
            return try await insert(format: card.format, id: card.insertionID, position: position, store: store,
                                    mode: mode, baseURL: baseURL)
        } catch {
            let target = "\(card.format.rawValue) \(card.insertionID.debugDescription)"
            return CommandReply(message: error.localizedDescription, accepted: false,
                                insertionDiagnostic: .validation(reason: "payload_unavailable", target: target))
        }
    }

    static func insert(
        format: DeviceFormat, id: String, position: InsertPosition, store: LibraryStore, mode: Mode,
        baseURL: URL
    ) async throws -> CommandReply {
        let target = "\(format.rawValue) \(id.debugDescription)"
        let canonicalID = try format.canonicalID(id)
        let payload: String
        do {
            payload = try Self.payload(for: format, canonicalID: canonicalID, store: store)
        } catch {
            return CommandReply(message: error.localizedDescription, accepted: false,
                                insertionDiagnostic: .validation(reason: "payload_unavailable", target: target))
        }
        do {
            let route = baseURL.appendingPathComponent(mode.rawValue, isDirectory: true)
            let response = try await ControllerClient.post(
                to: route.appendingPathComponent(format.rawValue),
                body: payload,
                headers: headers(position: position)
            )
            var reply = response.reply { $0.hasPrefix(mode.acceptedPrefix) }
            if !reply.accepted {
                reply.insertionDiagnostic = failureDiagnostic(response, line: reply.message, target: target)
            }
            return reply
        } catch {
            return CommandReply(message: error.localizedDescription, accepted: false,
                                insertionDiagnostic: .communication(error, target: target))
        }
    }

    struct BatchItem {
        let format: DeviceFormat
        let target: String
        let collapse: Bool
        let hideWindow: Bool
        fileprivate let payload: String

        init(
            format: DeviceFormat, id: String, target: String, collapse: Bool, hideWindow: Bool, store: LibraryStore
        ) throws {
            let canonicalID = try format.canonicalID(id)
            let payload = try InsertionClient.payload(for: format, canonicalID: canonicalID, store: store)
            guard payload.utf8.count <= 1024,
                  !payload.unicodeScalars.contains(where: {
                      (0...31).contains($0.value) || (127...159).contains($0.value)
                  }) else {
                throw LauncherError("Invalid device ID or preset path.")
            }
            self.format = format
            self.target = target
            self.collapse = collapse
            self.hideWindow = hideWindow
            self.payload = payload
        }
    }

    static func insertBatch(
        _ items: [BatchItem], position: InsertPosition,
        baseURL: URL = ControllerClient.baseURL
    ) async throws -> [CommandReply] {
        let batchTarget = "batch (\(items.count) items)"
        let rows = items.map { item in
            let flags = (item.collapse ? "c" : "") + (item.hideWindow ? "h" : "")
            return "\(item.format.rawValue)\t\(flags)\t\(item.payload)"
        }
        let response: ControllerClient.Response
        do {
            response = try await ControllerClient.post(
                to: baseURL.appendingPathComponent("insert-batch"),
                body: rows.joined(separator: "\n"),
                headers: headers(position: position),
                timeout: Double(items.count) * 4.5 + 6
            )
        } catch {
            throw InsertionDiagnosticError(
                message: "Insertion batch · \(error.localizedDescription) · confirmed_insertions=unknown",
                diagnostic: .communication(error, target: batchTarget)
            )
        }
        let lines = response.message.components(separatedBy: "\n")
        let status = response.http?.statusCode
        if status == 400 {
            let row = response.message.split(separator: " ").first { $0.hasPrefix("item=") }
                .flatMap { Int($0.dropFirst("item=".count)) }
            let target = row.flatMap { (1...items.count).contains($0) ? items[$0 - 1].target : nil }
            throw InsertionDiagnosticError(
                message: "\(target ?? "Insertion batch") · \(response.message)",
                diagnostic: failureDiagnostic(response, line: response.message, target: target ?? batchTarget)
            )
        }

        guard lines.count <= items.count, [202, 409, 503].contains(status ?? 0) else {
            throw InsertionDiagnosticError(
                message: "Insertion batch · \(response.message) · confirmed_insertions=unknown",
                diagnostic: failureDiagnostic(response, line: response.message, target: batchTarget)
            )
        }
        let replies = zip(items, lines).enumerated().map { index, pair in
            let (item, line) = pair
            let prefix = item.collapse ? Mode.collapsed.acceptedPrefix : "accepted inserted position="
            if line.hasPrefix(prefix) {
                return CommandReply(message: line, accepted: true)
            }
            let count = line.contains(" confirmed_insertions=") ? "" : " · confirmed_insertions=unknown"
            let target = line.hasPrefix("error controller_") ? batchTarget : item.target
            return CommandReply(message: "\(item.target) · \(line)\(count)", accepted: false,
                                insertionDiagnostic: failureDiagnostic(response, line: line, target: target,
                                                                       priorConfirmed: index))
        }
        let complete = status == 202 && replies.count == items.count && replies.allSatisfy(\.accepted)
        let stopped = status != 202 && replies.last?.accepted == false && replies.dropLast().allSatisfy(\.accepted)
        guard complete || stopped else {
            throw InsertionDiagnosticError(
                message: "Insertion batch · Unexpected response · confirmed_insertions=unknown",
                diagnostic: .unknown(stage: "communication", reason: "unexpected_response", target: batchTarget)
            )
        }
        return replies
    }

    private static func failureDiagnostic(
        _ response: ControllerClient.Response, line: String, target: String, priorConfirmed: Int = 0
    ) -> InsertionDiagnostic {
        if let details = response.http?.value(forHTTPHeaderField: "X-Bitwig-Device-Launcher-Insertion-Diagnostic") {
            return InsertionDiagnostic(details: details, target: target)
        }

        // Older extensions supply the error code and, for a batch, may supply the confirmed count.
        let fields = line.split(separator: " ")
        let reason = fields.first == "error" && fields.count > 1 ? String(fields[1]) : "unexpected_response"
        let confirmed = fields.first { $0.hasPrefix("confirmed_insertions=") }
            .flatMap { Int($0.dropFirst("confirmed_insertions=".count)) }.map(String.init)
        let (stage, requested, defaultCount): (String, String, String)
        if response.http?.statusCode == 400 {
            return .validation(reason: reason, target: target)
        }
        switch reason {
        case "no_selected_track", "cursor_pinned", "insertion_target_unavailable", "insertion_chain_too_large":
            (stage, requested, defaultCount) = ("target", "no", String(priorConfirmed))
        case "controller_busy":
            (stage, requested, defaultCount) = ("dispatch", "no", "0")
        case "insertion_unverified":
            (stage, requested, defaultCount) = ("insertion", "unknown", String(priorConfirmed))
        case "insertion_request_failed", "verified_insertion_failed":
            (stage, requested, defaultCount) = ("insertion", "unknown", "unknown")
        case "controller_dispatch_failed":
            (stage, requested, defaultCount) = ("dispatch", "unknown", "unknown")
        case "collapse_unverified":
            (stage, requested, defaultCount) = ("collapse", "yes", String(priorConfirmed + 1))
        case "window_hide_unverified":
            (stage, requested, defaultCount) = ("window", "yes", String(priorConfirmed + 1))
        default:
            (stage, requested, defaultCount) = ("communication", "unknown", "unknown")
        }
        return InsertionDiagnostic(stage: stage, reason: reason, requested: requested,
                                   confirmed: confirmed ?? defaultCount, target: target)
    }

    private static func payload(for format: DeviceFormat, canonicalID: String, store: LibraryStore) throws -> String {
        format == .preset ? try store.presetURL(named: canonicalID).path : canonicalID
    }
}

struct InsertCommand {
    private enum Modifier: String {
        case collapse
        case hideWindow = "hide-window"
        case wait
    }

    private struct Option {
        let name: String
        let value: String?
        var modifiers: Set<Modifier> = []
    }

    private let devices: [(format: DeviceFormat, id: String, modifiers: Set<Modifier>)]
    private let position: InsertPosition?
    private let allModifiers: Set<Modifier>

    private static func invalidArgument(_ name: String, _ reason: String) -> InsertionDiagnosticError {
        .validation("Insertion argument \(name.debugDescription) · \(reason) · confirmed_insertions=0",
                    reason: "invalid_argument", target: "argument \(name.debugDescription)")
    }

    private init(options: [Option]) throws {
        var devices: [(format: DeviceFormat, id: String, modifiers: Set<Modifier>)] = []
        var format: DeviceFormat?
        var ids: [(id: String, modifiers: Set<Modifier>)] = []
        var position: InsertPosition?
        var allModifiers: Set<Modifier> = []
        for option in options {
            if let modifier = Modifier(rawValue: option.name) {
                guard option.value == nil, allModifiers.insert(modifier).inserted else {
                    throw Self.invalidArgument(option.name, "Unexpected value or duplicate modifier")
                }
                continue
            }
            guard let value = option.value else { throw Self.invalidArgument(option.name, "Missing value") }
            switch option.name {
            case "format":
                guard let next = DeviceFormat(rawValue: value), next != .unassigned else {
                    throw Self.invalidArgument("format", "Unsupported format \(value.debugDescription)")
                }
                if let format {
                    guard !ids.isEmpty else { throw Self.invalidArgument("device-id", "Missing ID before next format") }
                    devices.append(contentsOf: ids.map { (format, $0.id, $0.modifiers) })
                    ids.removeAll()
                }
                format = next
            case "device-id":
                ids.append((value, option.modifiers))
            case "position":
                guard position == nil, let next = InsertPosition(rawValue: value.capitalized) else {
                    throw Self.invalidArgument("position", "Invalid or duplicate position \(value.debugDescription)")
                }
                position = next
            default:
                throw Self.invalidArgument(option.name, "Unknown argument")
            }
        }
        guard let format else { throw Self.invalidArgument("format", "Missing format") }
        guard !ids.isEmpty else { throw Self.invalidArgument("device-id", "Missing ID") }
        devices.append(contentsOf: ids.map { (format, $0.id, $0.modifiers) })
        self.devices = devices
        self.position = position
        self.allModifiers = allModifiers
    }

    private static func apply(_ modifier: Modifier, to ids: Range<Int>, in options: inout [Option]) -> Bool {
        guard !options[ids.lowerBound].modifiers.contains(modifier) else { return false }
        for index in ids {
            options[index].modifiers.insert(modifier)
        }
        return true
    }

    init(arguments: ArraySlice<String>) throws {
        var remaining = arguments
        var options: [Option] = []
        var previousIDs: Range<Int>?
        var hasIDs = false
        while let flag = remaining.popFirst() {
            guard flag.hasPrefix("--") else { throw Self.invalidArgument(flag, "Expected an option") }
            let option = String(flag.dropFirst(2))
            if option == "collapse-group" || (option == "hide-window" && previousIDs != nil) {
                guard let previousIDs else {
                    throw Self.invalidArgument(flag, "Place after --device-id in the same format group")
                }
                let modifier: Modifier = option == "collapse-group" ? .collapse : .hideWindow
                guard Self.apply(modifier, to: previousIDs, in: &options) else {
                    throw Self.invalidArgument(flag, "Duplicate modifier")
                }
                continue
            }
            if let modifier = Modifier(rawValue: option) {
                guard modifier != .hideWindow || !hasIDs else {
                    throw Self.invalidArgument(flag, "Place before the first ID or immediately after the target IDs")
                }
                options.append(Option(name: option, value: nil))
                continue
            }
            guard let value = remaining.popFirst(),
                  !["--format", "--device-id", "--position", "--collapse", "--hide-window"].contains(value)
            else { throw Self.invalidArgument(flag, "Missing value") }
            let start = options.count
            options.append(Option(name: option, value: value))
            if option == "device-id" {
                while let id = remaining.first, !id.hasPrefix("--") {
                    options.append(Option(name: option, value: id))
                    remaining.removeFirst()
                }
                previousIDs = start..<options.count
                hasIDs = true
            } else if option == "format" {
                previousIDs = nil
            }
        }
        try self.init(options: options)
    }

    init(url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == LauncherCommand.scheme, components.host == "insert",
              components.percentEncodedPath.isEmpty, components.fragment == nil,
              components.user == nil, components.password == nil, components.port == nil,
              let items = components.percentEncodedQueryItems else {
            throw Self.invalidArgument("URL", "Invalid insert URL or missing query")
        }
        var options: [Option] = []
        var previousIDs: Range<Int>?
        var hasIDs = false
        for item in items {
            guard let name = item.name.removingPercentEncoding else {
                throw Self.invalidArgument(item.name, "Invalid URL encoding")
            }
            let start = options.count
            if let modifier = Modifier(rawValue: name), modifier != .wait {
                guard item.value == nil else { throw Self.invalidArgument(name, "A modifier takes no value") }
                if let previousIDs {
                    guard Self.apply(modifier, to: previousIDs, in: &options) else {
                        throw Self.invalidArgument(name, "Duplicate modifier")
                    }
                } else {
                    guard modifier == .hideWindow, !hasIDs else {
                        throw Self.invalidArgument(name, "Place after device-id or device-ids")
                    }
                    options.append(Option(name: name, value: nil))
                }
                continue
            }
            switch name {
            case "device-ids":
                guard let value = item.value, !value.isEmpty else {
                    throw Self.invalidArgument(name, "Missing ID list")
                }
                // Split before decoding so %2C can be part of an individual ID.
                for part in value.split(separator: ",", omittingEmptySubsequences: false) {
                    guard let id = String(part).removingPercentEncoding, !id.isEmpty else {
                        throw Self.invalidArgument(name, "Missing or invalid ID at list position \(options.count - start + 1)")
                    }
                    options.append(Option(name: "device-id", value: id))
                }
                previousIDs = start..<options.count
                hasIDs = true
            default:
                let value = item.value?.removingPercentEncoding
                guard item.value == nil || value != nil else {
                    throw Self.invalidArgument(name, "Invalid URL encoding")
                }
                options.append(Option(name: name, value: value))
                if name == "device-id" {
                    previousIDs = start..<options.count
                    hasIDs = true
                } else if name == "format" {
                    previousIDs = nil
                }
            }
        }
        try self.init(options: options)
    }

    @MainActor
    func run(
        library: LauncherLibrary, store: LibraryStore, baseURL: URL = ControllerClient.baseURL,
        report: (String, CommandReply) -> Void
    ) async throws -> Bool {
        let position = position ?? library.position
        if devices.count > 1 || allModifiers.contains(.hideWindow) || devices.contains(where: {
            $0.modifiers.contains(.hideWindow)
        }) {
            guard devices.count <= 129 else {
                throw InsertionDiagnosticError.validation(
                    "Insertion batch · The insertion chain is too large · confirmed_insertions=0",
                    reason: "batch_too_large", target: diagnosticTarget
                )
            }
            let items = try devices.enumerated().map { index, device in
                let target = "Item \(index + 1) (\(device.format.rawValue) \(device.id.debugDescription))"
                do {
                    let modifiers = allModifiers.union(device.modifiers)
                    return try InsertionClient.BatchItem(
                        format: device.format, id: device.id, target: target, collapse: modifiers.contains(.collapse),
                        hideWindow: modifiers.contains(.hideWindow), store: store
                    )
                } catch {
                    throw InsertionDiagnosticError.validation(
                        "\(target) · \(error.localizedDescription) · confirmed_insertions=0",
                        reason: "device_validation_failed", target: target
                    )
                }
            }
            let replies = try await InsertionClient.insertBatch(items, position: position, baseURL: baseURL)
            for (device, reply) in zip(devices, replies) {
                report(library.cardTitle(format: device.format, id: device.id) ?? device.id, reply)
            }
            return replies.count == items.count && replies.allSatisfy(\.accepted)
        }

        let device = devices[0]
        let collapse = allModifiers.contains(.collapse) || device.modifiers.contains(.collapse)
        let mode: InsertionClient.Mode = if collapse {
            .collapsed
        } else if allModifiers.contains(.wait) {
            .verified
        } else {
            .standard
        }
        let reply: CommandReply
        do {
            reply = try await InsertionClient.insert(format: device.format, id: device.id, position: position,
                                                     store: store, mode: mode, baseURL: baseURL)
        } catch {
            throw InsertionDiagnosticError.validation(error.localizedDescription,
                                                      reason: "device_validation_failed", target: diagnosticTarget)
        }
        report(library.cardTitle(format: device.format, id: device.id) ?? device.id, reply)
        return reply.accepted
    }

    var diagnosticTarget: String {
        guard devices.count == 1, let device = devices.first else { return "batch (\(devices.count) items)" }
        return "\(device.format.rawValue) \(device.id.debugDescription)"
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

enum MixViewToggle: String {
    case devices = "device/section/toggle"
    case sendsAndReturns = "mixer/sends-returns/toggle"

    var activityName: String {
        switch self {
        case .devices: "Mix View Devices Section"
        case .sendsAndReturns: "Mix View Sends and Returns"
        }
    }

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == LauncherCommand.scheme, let host = components.host,
              components.percentEncodedQuery == nil, components.fragment == nil, components.user == nil,
              components.password == nil, components.port == nil else { return nil }
        self.init(rawValue: host + components.percentEncodedPath)
    }

    init?(arguments: [String]) {
        guard arguments.count == 3 else { return nil }
        self.init(rawValue: arguments.joined(separator: "/"))
    }

    func send(baseURL: URL = ControllerClient.baseURL) async -> CommandReply {
        do {
            let response = try await ControllerClient.post(
                to: baseURL.appendingPathComponent(rawValue), body: "", headers: [:]
            )
            return response.reply { $0 == "accepted result_unverified" }
        } catch {
            return CommandReply(message: error.localizedDescription, accepted: false)
        }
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
    static func run(
        _ arguments: [String], store configuredStore: @autoclosure () -> LibraryStore? = LibraryStore.configured,
        baseURL: URL = ControllerClient.baseURL, activity: ActivityLog = ActivityLog()
    ) async -> Int32 {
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
            if let command = MixViewToggle(arguments: arguments) {
                let reply = await command.send(baseURL: baseURL)
                return report(reply, for: command.activityName, activity: activity)
            }
            if arguments.first == "device" {
                return try await runDeviceCommand(arguments.dropFirst())
            }
            guard arguments.first == "insert" else { throw usage }
            let command = try InsertCommand(arguments: arguments.dropFirst())
            guard let store = configuredStore() else {
                throw InsertionDiagnosticError.validation(
                    "Open Device Launcher and choose the Bitwig My Library folder first.",
                    reason: "library_not_configured", target: command.diagnosticTarget
                )
            }
            let library: LauncherLibrary
            do {
                library = try store.load()
            } catch {
                throw InsertionDiagnosticError.validation(error.localizedDescription,
                                                          reason: "library_unavailable", target: command.diagnosticTarget)
            }
            let accepted = try await command.run(library: library, store: store, baseURL: baseURL) { title, reply in
                _ = report(reply, for: title, activity: activity)
            }
            return accepted ? 0 : 1
        } catch {
            if let command = arguments.first, ["insert", "device", "mixer"].contains(command) {
                publish(message: InsertionDiagnosticError.activityMessage(for: error), accepted: false, activity: activity)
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

    private static func report(_ reply: CommandReply, for name: String, activity: ActivityLog = ActivityLog()) -> Int32 {
        publish(message: "\(name) · \(reply.activityMessage)", accepted: reply.accepted, activity: activity)
        print(reply.message)
        return reply.accepted ? 0 : 1
    }

    private static func publish(message: String, accepted: Bool, activity: ActivityLog) {
        do {
            try activity.append(ActivityEntry(message: message, failed: !accepted))
        } catch {
            FileHandle.standardError.write(Data("Activity log: \(error.localizedDescription)\n".utf8))
        }
    }

    private static var usage: LauncherError {
        LauncherError("""
            Usage: DeviceLauncher show | toggle
                   DeviceLauncher insert [--position <end|right>] [--wait] [--collapse] [--hide-window] --format <bitwig-native|vst3|clap|vst2|bitwig-preset> --device-id <ID or .bwpreset filename> [<ID> ...] [--collapse-group] [--hide-window]
                   Repeat --format before the next IDs to change formats.
                   Use --wait to require insertion confirmation. Multiple IDs and display options already require it.
                   Place --collapse-group after an ID or ID list to fold that group. --collapse folds all devices.
                   Place --hide-window before the first IDs for all devices, or after an ID or ID list for that group.
                   DeviceLauncher device set --track master --name <display name> [--enabled <on|off>] [--window <show|hide>]
                   Specify at least one of --enabled or --window.
                   DeviceLauncher device toggle --track master --name <display name>
                   DeviceLauncher device section toggle
                   DeviceLauncher mixer sends-returns toggle
                   DeviceLauncher device chain [cancel]
            """)
    }
}
