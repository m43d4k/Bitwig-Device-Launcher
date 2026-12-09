import Foundation

private final class ControllerStub: URLProtocol {
    static var requests: [URLRequest] = []
    static var payloads: [Data] = []
    static var status = 202
    static var body = ""
    static var error: URLError?
    static var headers: [String: String] = [:]
    static var deferResponse: ((ControllerStub) -> Void)?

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
        if let deferResponse = Self.deferResponse {
            deferResponse(self)
        } else {
            sendResponse()
        }
    }

    func sendResponse() {
        if let error = Self.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil,
                                       headerFields: Self.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func respond(_ body: String, status: Int = 202, error: URLError? = nil, headers: [String: String] = [:]) {
        requests = []
        payloads = []
        self.status = status
        self.body = body
        self.error = error
        self.headers = headers
        deferResponse = nil
    }
}

@main
struct InsertCommandTest {
    private static let baseURL = URL(string: "http://controller.test")!
    private static let cards = ["A", "B", "C", "--collapse-group", "--wait"]
        .map { DeviceCard(title: $0, format: .clap, deviceID: $0) }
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
        try store.save(library)

        let activity = ActivityLog(directory: folder.appendingPathComponent("Activity"))
        try await deviceSectionToggle(activity)
        try await sendsAndReturnsToggle(activity)
        try await unregisteredInsertions(library, store, activity)
        try await waitForCLIReply(store, activity)
        try await insertionFailureActivity(store, activity)
        try await waitRequests(library, store)

        for (options, route, payload, reply) in [
            (["--format", "clap", "--device-id", "A"], "/insert/clap", "A", "accepted result_unverified position=End"),
            (["--collapse", "--format", "clap", "--device-id", "A"], "/insert-collapsed/clap",
             "A", "accepted collapsed position=End"),
            (["--format", "clap", "--device-id", "A", "--hide-window"], "/insert-batch",
             "clap\th\tA", "accepted inserted position=End"),
            (["--format", "clap", "--device-id", "--collapse-group"], "/insert/clap",
             "--collapse-group", "accepted result_unverified position=End"),
            (["--format", "clap", "--device-id", "--wait"], "/insert/clap",
             "--wait", "accepted result_unverified position=End"),
            (["--format", "clap", "--device-id", "A", "--collapse-group"], "/insert-collapsed/clap",
             "A", "accepted collapsed position=End")
        ] {
            ControllerStub.respond(reply)
            let (accepted, replies) = try await run(InsertCommand(arguments: options[...]), library, store)
            precondition(accepted && replies.map(\.message) == [reply])
            precondition(ControllerStub.requests.map { $0.url!.path } == [route])
            precondition(ControllerStub.payloads == [Data(payload.utf8)])
        }

        try await collapseGroupRequests(library, store)

        for (command, flags) in [
            (try InsertCommand(arguments: ["--position", "right", "--format", "clap", "--device-id", "A", "B"][...]),
             "clap\t\tA\nclap\t\tB"),
            (try InsertCommand(url: url("format=clap&position=right&device-id=A&hide-window&device-id=UNKNOWN")),
             "clap\th\tA\nclap\t\tUNKNOWN")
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

    @MainActor
    private static func deviceSectionToggle(_ activity: ActivityLog) async throws {
        let url = "bitwig-device-launcher://device/section/toggle"
        precondition(MixViewToggle(url: URL(string: url)!) == .devices)
        precondition(MixViewToggle(url: URL(string: url + "?track=master")!) == nil)
        precondition(MixViewToggle(url: URL(string: "bitwig-device-launcher://device/toggle")!) == nil)

        let arguments = ["device", "section", "toggle"]
        ControllerStub.respond("accepted result_unverified")
        let code = await LauncherCommand.run(arguments, store: nil, baseURL: baseURL, activity: activity)
        precondition(code == 0)
        precondition(ControllerStub.requests.map { $0.url!.path } == ["/device/section/toggle"])
        precondition(ControllerStub.requests.first?.httpMethod == "POST")
        precondition(ControllerStub.requests.first?.value(forHTTPHeaderField: "X-Bitwig-Device-Launcher") == "1")
        let entry = try activity.recent().first
        precondition(entry?.message.hasPrefix("Mix View Devices Section · ") == true && entry?.failed == false)

        ControllerStub.respond("error device_section_toggle_failed result_unknown", status: 500)
        let failureCode = await LauncherCommand.run(arguments, store: nil, baseURL: baseURL, activity: activity)
        let failure = try activity.recent().first
        precondition(failureCode == 1 && failure?.failed == true)
    }

    @MainActor
    private static func sendsAndReturnsToggle(_ activity: ActivityLog) async throws {
        let url = "bitwig-device-launcher://mixer/sends-returns/toggle"
        precondition(MixViewToggle(url: URL(string: url)!) == .sendsAndReturns)
        precondition(MixViewToggle(url: URL(string: url + "?visible=on")!) == nil)

        let arguments = ["mixer", "sends-returns", "toggle"]
        ControllerStub.respond("accepted result_unverified")
        let code = await LauncherCommand.run(arguments, store: nil, baseURL: baseURL, activity: activity)
        precondition(code == 0)
        precondition(ControllerStub.requests.map { $0.url!.path } == ["/mixer/sends-returns/toggle"])
        precondition(ControllerStub.requests.first?.httpMethod == "POST")
        precondition(ControllerStub.requests.first?.value(forHTTPHeaderField: "X-Bitwig-Device-Launcher") == "1")
        let entry = try activity.recent().first
        precondition(entry?.message.hasPrefix("Mix View Sends and Returns · ") == true && entry?.failed == false)
    }

    @MainActor
    private static func unregisteredInsertions(
        _ library: LauncherLibrary, _ store: LibraryStore, _ activity: ActivityLog
    ) async throws {
        let reply = "accepted result_unverified position=End"
        let id = "com.example.Unregistered"
        ControllerStub.respond(reply)
        let code = await LauncherCommand.run(
            ["insert", "--format", "clap", "--device-id", "clap:\(id):1.2"],
            store: store, baseURL: baseURL, activity: activity
        )
        precondition(code == 0, "CLI rejected an unregistered device ID")
        precondition(ControllerStub.requests.map { $0.url!.path } == ["/insert/clap"])
        precondition(ControllerStub.payloads == [Data(id.utf8)])
        let entry = try activity.recent().first
        precondition(entry?.message.contains(id) == true && entry?.failed == false)

        let preset = store.myLibrary.appendingPathComponent("Unregistered Preset.bwpreset")
        try Data().write(to: preset)
        ControllerStub.respond(reply)
        let (accepted, _) = try await run(
            InsertCommand(url: url("format=bitwig-preset&device-id=Unregistered%20Preset.bwpreset")), library, store
        )
        precondition(accepted && ControllerStub.requests.map { $0.url!.path } == ["/insert/bitwig-preset"])
        precondition(ControllerStub.payloads.count == 1)
        let path = String(decoding: ControllerStub.payloads[0], as: UTF8.self)
        precondition(path.hasPrefix("/"))
        precondition(URL(fileURLWithPath: path).resolvingSymlinksInPath().path == preset.resolvingSymlinksInPath().path,
                     "Unexpected preset request path: \(path)")
    }

    private static func waitForCLIReply(_ store: LibraryStore, _ activity: ActivityLog) async throws {
        let arguments = ["insert", "--format", "clap", "--device-id", "A"]
        ControllerStub.respond("accepted result_unverified position=End")
        let ordinaryCode = await LauncherCommand.run(arguments, store: store, baseURL: baseURL, activity: activity)
        precondition(ordinaryCode == 0 && ControllerStub.requests.first?.url?.path == "/insert/clap")

        let waitingArguments = arguments + ["--wait"]
        for (body, status, expectedCode) in [
            ("accepted inserted position=End", 202, Int32(0)),
            ("error insertion_unverified result_unknown", 409, Int32(1))
        ] {
            ControllerStub.respond(body, status: status)
            let (requests, incoming) = AsyncStream.makeStream(of: ControllerStub.self)
            ControllerStub.deferResponse = { incoming.yield($0) }
            var finished = false
            let cli = Task { @MainActor in
                let code = await LauncherCommand.run(
                    waitingArguments, store: store, baseURL: baseURL, activity: activity
                )
                finished = true
                incoming.finish()
                return code
            }
            var iterator = requests.makeAsyncIterator()
            guard let pending = await iterator.next() else {
                preconditionFailure("CLI exited before sending its insertion request")
            }
            precondition(pending.request.url?.path == "/insert-verified/clap")
            try await Task.sleep(for: .milliseconds(100))
            precondition(!finished, "CLI exited before receiving the insertion reply")
            pending.sendResponse()
            let code = await cli.value
            precondition(code == expectedCode)
            let loggedReply = try activity.recent().first
            precondition(loggedReply?.message.contains("A · \(body)") == true
                && loggedReply?.failed == (expectedCode != 0))
            if expectedCode == 0 {
                precondition(loggedReply?.message == "A · \(body)")
            }
        }

        ControllerStub.respond("", error: URLError(.timedOut))
        let code = await LauncherCommand.run(waitingArguments, store: store, baseURL: baseURL, activity: activity)
        precondition(code == 1)
        let timeoutReply = try activity.recent().first?.message
        precondition(timeoutReply?.contains("A · \(URLError(.timedOut).localizedDescription)") == true)
        precondition(timeoutReply?.contains("stage=communication reason=communication_timeout") == true)
        precondition(timeoutReply?.contains("request_sent=unknown confirmed_insertions=unknown") == true)
        precondition(ControllerStub.requests.first?.timeoutInterval == 5)
    }

    @MainActor
    private static func insertionFailureActivity(_ store: LibraryStore, _ activity: ActivityLog) async throws {
        let arguments = ["insert", "--format", "clap", "--device-id", "A", "B"]
        let header = "X-Bitwig-Device-Launcher-Insertion-Diagnostic"
        let diagnostic = "stage=target reason=sibling_bank_attach_pending request_sent=no confirmed_insertions=1"
        ControllerStub.respond("accepted inserted position=End\nerror insertion_target_unavailable confirmed_insertions=1",
                               status: 409, headers: [header: diagnostic])
        let code = await LauncherCommand.run(arguments, store: store, baseURL: baseURL, activity: activity)
        let entry = try activity.recent().first
        precondition(code == 1 && entry?.failed == true)
        precondition(entry?.message.contains(diagnostic) == true)
        precondition(entry?.message.contains("target=Item 2 (clap \"B\")") == true)
        precondition(entry?.message.contains("error insertion_target_unavailable confirmed_insertions=1") == true)
        precondition(ControllerStub.requests.first?.value(
            forHTTPHeaderField: "X-Bitwig-Device-Launcher-Insertion-Diagnostics"
        ) == "1")

        ControllerStub.respond("")
        let invalidCode = await LauncherCommand.run(
            arguments + ["--format", "bitwig-native", "--device-id", "INVALID"],
            store: store, baseURL: baseURL, activity: activity
        )
        let invalid = try activity.recent().first
        precondition(invalidCode == 1 && ControllerStub.requests.isEmpty)
        precondition(invalid?.message.contains("stage=validation") == true)
        precondition(invalid?.message.contains("request_sent=no confirmed_insertions=0") == true)
        precondition(invalid?.message.contains("target=Item 3 (bitwig-native \"INVALID\")") == true)

        ControllerStub.respond("error controller_timeout result_unknown", status: 504)
        let timeoutCode = await LauncherCommand.run(arguments, store: store, baseURL: baseURL, activity: activity)
        let timeout = try activity.recent().first
        precondition(timeoutCode == 1 && timeout?.failed == true)
        precondition(timeout?.message.contains("stage=communication reason=controller_timeout") == true)
        precondition(timeout?.message.contains("request_sent=unknown confirmed_insertions=unknown target=batch (2 items)") == true)
    }

    @MainActor
    private static func waitRequests(_ library: LauncherLibrary, _ store: LibraryStore) async throws {
        for (options, query, path, payload, reply) in [
            (["--device-id", "A", "--wait"], "device-id=A&wait", "/insert-verified/clap",
             "A", "accepted inserted position=End"),
            (["--wait", "--device-id", "A", "--collapse-group"], "wait&device-id=A&collapse", "/insert-collapsed/clap",
             "A", "accepted collapsed position=End"),
            (["--device-id", "A", "--wait", "--hide-window"], "device-id=A&wait&hide-window", "/insert-batch",
             "clap\th\tA", "accepted inserted position=End"),
            (["--wait", "--device-id", "A", "--collapse-group", "--hide-window"],
             "wait&device-id=A&collapse&hide-window", "/insert-batch", "clap\tch\tA", "accepted collapsed position=End"),
            (["--device-id", "A", "B", "--wait"], "device-ids=A,B&wait", "/insert-batch",
             "clap\t\tA\nclap\t\tB", "accepted inserted position=End\naccepted inserted position=End")
        ] {
            let arguments = ["--format", "clap"] + options
            for command in [try InsertCommand(arguments: arguments[...]),
                            try InsertCommand(url: url("format=clap&" + query))] {
                ControllerStub.respond(reply)
                let (accepted, replies) = try await run(command, library, store)
                precondition(accepted && replies.map(\.message) == reply.components(separatedBy: "\n"))
                precondition(ControllerStub.requests.count == 1)
                let request = ControllerStub.requests[0]
                precondition(request.httpMethod == "POST" && request.url?.path == path)
                precondition(request.value(forHTTPHeaderField: "X-Bitwig-Device-Launcher") == "1")
                precondition(request.value(forHTTPHeaderField: "X-Bitwig-Device-Launcher-Position") == "End")
                precondition(ControllerStub.payloads == [Data(payload.utf8)])
            }
        }

        ControllerStub.respond("")
        for query in ["format=clap&device-id=A&wait=1", "format=clap&wait&device-id=A&wait"] {
            do {
                _ = try await run(InsertCommand(url: url(query)), library, store)
                preconditionFailure("invalid wait flag was accepted")
            } catch {
                precondition(error.localizedDescription.contains("wait"))
                precondition(ControllerStub.requests.isEmpty)
            }
        }
    }

    @MainActor
    private static func collapseGroupRequests(_ library: LauncherLibrary, _ store: LibraryStore) async throws {
        let prefix = ["--position", "right", "--format", "clap"]
        for (arguments, flags) in [
            (["--device-id", "A", "B", "--collapse", "--device-id", "C"], ["c", "c", "c"]),
            (["--device-id", "A", "--collapse-group", "--device-id", "B", "C"], ["c", "", ""]),
            (["--device-id", "A", "B", "--collapse-group", "--device-id", "C"], ["c", "c", ""]),
            (["--device-id", "A", "B", "--collapse-group", "--device-id", "C", "--collapse"], ["c", "c", "c"]),
            (["--device-id", "A", "B", "--collapse-group", "--hide-window", "--device-id", "C"], ["ch", "ch", ""]),
            (["--device-id", "A", "B", "--hide-window", "--collapse-group", "--device-id", "C"], ["ch", "ch", ""])
        ] {
            try await checkCollapseBatch(InsertCommand(arguments: (prefix + arguments)[...]), flags, library, store)
        }
        try await checkCollapseBatch(
            InsertCommand(url: url("format=clap&position=right&device-ids=A,B&collapse&hide-window&device-id=C")),
            ["ch", "ch", ""], library, store
        )

        for arguments in [
            ["--collapse-group", "--format", "clap", "--device-id", "A"],
            ["--format", "clap", "--device-id", "A", "--format", "vst3", "--collapse-group", "--device-id", "B"]
        ] {
            ControllerStub.respond("")
            do {
                _ = try await run(InsertCommand(arguments: arguments[...]), library, store)
                preconditionFailure("collapse-group without a preceding ID group was accepted")
            } catch {
                precondition(error.localizedDescription.contains("--collapse-group"))
                precondition(error.localizedDescription.contains("Place after --device-id"))
                precondition(error.localizedDescription.contains("confirmed_insertions=0"))
                precondition(ControllerStub.requests.isEmpty)
            }
        }
    }

    @MainActor
    private static func checkCollapseBatch(
        _ command: InsertCommand, _ flags: [String], _ library: LauncherLibrary, _ store: LibraryStore
    ) async throws {
        let response = flags.map { flag in
            "accepted \(flag.contains("c") ? "collapsed" : "inserted") position=Right"
        }.joined(separator: "\n")
        ControllerStub.respond(response)
        let (accepted, _) = try await run(command, library, store)
        precondition(accepted && ControllerStub.requests.count == 1)
        let request = ControllerStub.requests[0]
        precondition(request.url?.path == "/insert-batch")
        precondition(request.value(forHTTPHeaderField: "X-Bitwig-Device-Launcher-Position") == "Right")
        let payload = zip(flags, ["A", "B", "C"]).map { "clap\t\($0)\t\($1)" }.joined(separator: "\n")
        precondition(ControllerStub.payloads == [Data(payload.utf8)])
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
