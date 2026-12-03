import Foundation

private final class ControllerStub: URLProtocol {
    static var requests: [URLRequest] = []
    static var payloads: [Data] = []
    static var status = 202
    static var body = ""

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "controller.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)
        if let body = request.httpBody {
            Self.payloads.append(body)
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                precondition(count >= 0)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
            Self.payloads.append(body)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func respond(_ body: String, status: Int = 202) {
        requests = []
        payloads = []
        self.status = status
        self.body = body
    }
}

@main
struct InsertCommandTest {
    private static let baseURL = URL(string: "http://controller.test")!
    private static let cards = ["A", "B", "C"].map { DeviceCard(title: $0, format: .clap, deviceID: $0) }
        + [DeviceCard(title: "Missing", format: .preset, deviceID: "Missing.bwpreset")]

    @MainActor
    static func main() async throws {
        URLProtocol.registerClass(ControllerStub.self)
        defer { URLProtocol.unregisterClass(ControllerStub.self) }
        let library = LauncherLibrary(categories: [Category(name: "Test", subcategories: [
            Subcategory(name: "Test", cards: cards)
        ])])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LibraryStore(myLibrary: folder)

        for (options, route, reply) in [
            (["--format", "clap", "--device-id", "A"], "/insert/clap", "accepted result_unverified position=End"),
            (["--collapse", "--format", "clap", "--device-id", "A"], "/insert-collapsed/clap",
             "accepted collapsed position=End"),
            (["--format", "clap", "--device-id", "A", "--hide-window"], "/insert-batch",
             "accepted inserted position=End")
        ] {
            ControllerStub.respond(reply)
            let (accepted, replies) = try await run(InsertCommand(arguments: options[...]), library, store)
            precondition(accepted && replies.map(\.message) == [reply])
            precondition(ControllerStub.requests.map { $0.url!.path } == [route])
        }

        for (command, flags) in [
            (try InsertCommand(arguments: ["--position", "right", "--format", "clap", "--device-id", "A", "B"][...]),
             "clap\t\tA\nclap\t\tB"),
            (try InsertCommand(url: url("format=clap&position=right&device-id=A&hide-window&device-id=B")),
             "clap\th\tA\nclap\t\tB")
        ] {
            ControllerStub.respond("accepted inserted position=Right\naccepted inserted position=Right")
            let (accepted, _) = try await run(command, library, store)
            precondition(accepted && ControllerStub.requests.count == 1)
            let request = ControllerStub.requests[0]
            precondition(request.url?.path == "/insert-batch")
            precondition(request.value(forHTTPHeaderField: "X-Bitwig-Device-Launcher-Position") == "Right")
            precondition(ControllerStub.payloads == [Data(flags.utf8)])
        }

        for (query, reason) in [
            ("format=clap&device-ids=A,UNKNOWN", "not registered"),
            ("format=clap&device-id=A&format=bitwig-preset&device-id=Missing.bwpreset", "was not found"),
            ("format=clap&device-id=A&format=bitwig-native&device-id=INVALID", "UUID")
        ] {
            ControllerStub.respond("")
            do {
                _ = try await run(InsertCommand(url: url(query)), library, store)
                preconditionFailure("invalid final item was accepted")
            } catch {
                precondition(error.localizedDescription.contains(reason))
                precondition(error.localizedDescription.contains("Item 2"))
                precondition(error.localizedDescription.contains("confirmed_insertions=0"))
                precondition(ControllerStub.requests.isEmpty)
            }
        }
        do {
            _ = try InsertCommand(url: url("format=clap&device-ids=A,B&position=left"))
            preconditionFailure("invalid position was accepted")
        } catch {
            precondition(error.localizedDescription.contains("position"))
            precondition(error.localizedDescription.contains("confirmed_insertions=0"))
        }

        ControllerStub.respond("accepted inserted position=End\nerror window_hide_unverified inserted confirmed_insertions=2",
                               status: 409)
        let (accepted, replies) = try await run(
            InsertCommand(url: url("format=clap&device-id=A&device-id=B&hide-window&device-id=C")), library, store
        )
        precondition(!accepted && replies.count == 2)
        precondition(replies[1].message.contains("Item 2 (clap \"B\")"))
        precondition(replies[1].message.contains("window_hide_unverified inserted confirmed_insertions=2"))
    }

    private static func url(_ query: String) -> URL {
        URL(string: "bitwig-device-launcher://insert?\(query)")!
    }

    @MainActor
    private static func run(_ command: InsertCommand, _ library: LauncherLibrary, _ store: LibraryStore)
        async throws -> (Bool, [CommandReply]) {
        var replies: [CommandReply] = []
        let accepted = try await command.run(library: library, store: store, baseURL: baseURL) { _, reply in
            replies.append(reply)
        }
        return (accepted, replies)
    }
}
