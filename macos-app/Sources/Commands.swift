import AppKit

struct InsertReply {
    var message: String
    var accepted: Bool
}

enum InsertionClient {
    static func insert(
        card: DeviceCard, position: InsertPosition, store: LibraryStore,
        baseURL: URL = URL(string: "http://127.0.0.1:43187/insert/")!
    ) async -> InsertReply? {
        do {
            let id = try card.format.canonicalID(card.insertionID)
            let payload: String
            if card.format == .preset {
                guard let file = try store.presetURL(named: id) else { return nil }
                payload = file.path
            } else {
                payload = id
            }
            var request = URLRequest(
                url: baseURL.appendingPathComponent(card.format.rawValue),
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: 5
            )
            request.httpMethod = "POST"
            request.setValue("1", forHTTPHeaderField: "X-Bitwig-Device-Launcher")
            request.setValue(position.rawValue, forHTTPHeaderField: "X-Bitwig-Device-Launcher-Position")
            request.httpBody = Data(payload.utf8)
            let (data, response) = try await URLSession.shared.data(for: request)
            let body = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
            let status = (response as? HTTPURLResponse)?.statusCode
            let accepted = status == 202 && body.hasPrefix("accepted result_unverified position=")
            let message = body.isEmpty ? "The Bitwig extension returned no response text." : body
            return InsertReply(message: message, accepted: accepted)
        } catch {
            return InsertReply(message: error.localizedDescription, accepted: false)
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
            guard arguments.count == 5, arguments[0] == "insert" else { throw usage }
            let options = [arguments[1], arguments[3]]
            guard Set(options) == Set(["--format", "--device-id"]) else { throw usage }
            let formatValue = arguments[options[0] == "--format" ? 2 : 4]
            guard let format = DeviceFormat(rawValue: formatValue), format != .unassigned else { throw usage }
            let id = arguments[options[0] == "--device-id" ? 2 : 4]
            guard let store = LibraryStore.configured else {
                throw LauncherError("Open Device Launcher and choose the Bitwig My Library folder first.")
            }
            let library = try store.load()
            let card = try library.registeredCard(format: format, id: id)
            guard let reply = await InsertionClient.insert(
                card: card, position: library.position, store: store
            ) else { return 0 }
            publish(message: "\(card.title) · \(reply.message)", accepted: reply.accepted)
            print(reply.message)
            return reply.accepted ? 0 : 1
        } catch {
            if arguments.first == "insert" {
                publish(message: error.localizedDescription, accepted: false)
            }
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private static func publish(message: String, accepted: Bool) {
        do {
            try ActivityLog().append(ActivityEntry(message: message, failed: !accepted))
        } catch {
            FileHandle.standardError.write(Data("Activity log: \(error.localizedDescription)\n".utf8))
        }
    }

    private static var usage: LauncherError {
        LauncherError("Usage: DeviceLauncher show | toggle | insert --format <bitwig-native|vst3|clap|vst2|bitwig-preset> --device-id <ID or .bwpreset filename>")
    }
}
