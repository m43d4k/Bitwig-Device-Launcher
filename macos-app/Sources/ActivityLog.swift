import Darwin
import Foundation

struct ActivityEntry: Codable {
    var timestamp = Date()
    let message: String
    let failed: Bool
}

struct ActivityLog {
    var directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("dev.devicelauncher.bitwig-activity", isDirectory: true)

    func append(_ entry: ActivityEntry) throws {
        try createDirectory()
        let file = directory.appendingPathComponent(name(for: entry))
        try JSONEncoder().encode(entry).write(to: file, options: .atomic)
        for stale in try files().dropFirst(30) {
            do { try FileManager.default.removeItem(at: stale) }
            catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
    }

    func recent() throws -> [ActivityEntry] {
        try files().prefix(5).compactMap { file in
            do { return try JSONDecoder().decode(ActivityEntry.self, from: Data(contentsOf: file)) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        }
    }

    func observe(_ handler: @escaping () -> Void) throws -> DispatchSourceFileSystemObject {
        try createDirectory()
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .write, queue: .main
        )
        source.setEventHandler(handler: handler)
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private func createDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                   options: .skipsHiddenFiles)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func name(for entry: ActivityEntry) -> String {
        let microseconds = Int64(entry.timestamp.timeIntervalSince1970 * 1_000_000)
        return "\(microseconds)-\(UUID()).json"
    }
}
