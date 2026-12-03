import Foundation

enum DeviceFormat: String, CaseIterable, Codable {
    case native = "bitwig-native"
    case vst3, clap, vst2
    case preset = "bitwig-preset"
    case unassigned

    var title: String {
        switch self {
        case .native: "Bitwig Native"
        case .vst3: "VST3"
        case .clap: "CLAP"
        case .vst2: "VST2"
        case .preset: "Bitwig Preset"
        case .unassigned: "Unassigned"
        }
    }

    static func presetFilename(for name: String) throws -> String {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LauncherError("Enter the preset name in Identifier.")
        }
        let filename = name.hasSuffix(".bwpreset") ? name : name + ".bwpreset"
        return try DeviceFormat.preset.canonicalID(filename)
    }

    func canonicalID(_ value: String) throws -> String {
        guard !value.isEmpty else {
            throw LauncherError(self == .preset
                ? "Enter the preset name in Identifier."
                : "Enter a device ID in Edit Library.")
        }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.utf8.count <= 1024,
              !value.unicodeScalars.contains(where: {
                  (0...31).contains($0.value) || (127...159).contains($0.value)
              }) else {
            throw LauncherError("Invalid device ID.")
        }
        switch self {
        case .native:
            guard let id = UUID(uuidString: value) else {
                throw LauncherError("Enter the UUID of the Bitwig Native device.")
            }
            return id.uuidString.lowercased()
        case .vst2:
            guard let id = Int64(value), value.first != "+",
                  id >= Int64(Int32.min), id <= Int64(UInt32.max) else {
                throw LauncherError("Enter the VST2 device ID as a 32-bit decimal number.")
            }
            return String(Int32(truncatingIfNeeded: id))
        case .clap:
            guard value.hasPrefix("clap:") else { return value }
            let parts = value.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { return value }
            let id = String(parts[1])
            guard !id.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw LauncherError("Invalid CLAP device ID.")
            }
            return id
        case .vst3:
            return value
        case .preset:
            guard value.hasSuffix(".bwpreset"), value != ".bwpreset", !value.contains("/") else {
                throw LauncherError("Enter a .bwpreset filename without a folder path.")
            }
            return value
        case .unassigned:
            throw LauncherError("Choose a device format in Edit Library.")
        }
    }
}

enum InsertPosition: String, CaseIterable, Codable {
    case end = "End"
    case right = "Right"
}

struct LauncherError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct DeviceCard: Codable, Identifiable {
    var id = UUID()
    var title: String
    var identifier: String?
    var format: DeviceFormat
    var deviceID: String?
    var image: String? // Imported image path from older libraries.
    var collapse: Bool? // Older libraries omit this setting.

    var insertionID: String {
        // Earlier preset cards stored the filename in deviceID.
        deviceID ?? (format == .preset ? identifier : nil) ?? ""
    }
}

struct Subcategory: Codable, Identifiable {
    var id = UUID()
    var name: String
    var cards: [DeviceCard] = []
}

struct Category: Codable, Identifiable {
    var id = UUID()
    var name: String
    var subcategories: [Subcategory] = []
}

struct LauncherLibrary: Codable {
    var position: InsertPosition = .end
    var launcherWidth: Double = 760
    var categories: [Category] = []
    var launcherLayout: LauncherLayout?

    var layout: LauncherLayout {
        if let launcherLayout { return launcherLayout.constrained() }
        let width = Int(min(max(360, launcherWidth), 3840).rounded())
        return LauncherLayout(windowWidth: width)
    }

    func registeredCard(format: DeviceFormat, id: String) throws -> DeviceCard {
        let canonical = try format.canonicalID(id)
        for category in categories {
            for subcategory in category.subcategories {
                if let card = subcategory.cards.first(where: {
                    $0.format == format && (try? format.canonicalID($0.insertionID)) == canonical
                }) {
                    return card
                }
            }
        }
        throw LauncherError("This format and device ID are not registered.")
    }
}

struct LibraryStore {
    static let libraryPathKey = "MyLibraryPath"

    let directory: URL
    var myLibrary: URL { directory.deletingLastPathComponent() }

    init(myLibrary: URL) {
        directory = myLibrary.appendingPathComponent("Device Launcher", isDirectory: true)
    }

    static var configured: LibraryStore? {
        guard let path = UserDefaults.standard.string(forKey: libraryPathKey) else { return nil }
        return LibraryStore(myLibrary: URL(fileURLWithPath: path, isDirectory: true))
    }

    private var file: URL { directory.appendingPathComponent("launcher.json") }
    private var images: URL { directory.appendingPathComponent("Images", isDirectory: true) }

    func load() throws -> LauncherLibrary {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: myLibrary.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw LauncherError("The configured Bitwig My Library folder is unavailable.")
        }
        do {
            return try JSONDecoder().decode(LauncherLibrary.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return LauncherLibrary()
        }
    }

    func presetURL(named filename: String) throws -> URL {
        var searchError: Error?
        guard let files = FileManager.default.enumerator(
            at: myLibrary, includingPropertiesForKeys: [.isRegularFileKey],
            errorHandler: { _, error in
                searchError = error
                return false
            }
        ) else {
            throw LauncherError("Could not search the configured Bitwig My Library folder.")
        }

        var match: URL?
        for case let file as URL in files where file.lastPathComponent == filename {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            guard match == nil else { throw LauncherError("Multiple presets named “\(filename)” were found.") }
            match = file
        }
        if let searchError { throw searchError }
        guard let match else { throw LauncherError("Preset “\(filename)” was not found.") }
        return match
    }

    func save(_ library: LauncherLibrary) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: images, withIntermediateDirectories: true)
        for category in library.categories {
            for subcategory in category.subcategories {
                if let folder = imageDirectory(category: category.name, subcategory: subcategory.name) {
                    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                }
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(library)
        data.append(0x0a)
        try data.write(to: file, options: .atomic)
    }

    func imageURL(for card: DeviceCard, category: String, subcategory: String) -> URL? {
        if Self.isValidImageName(card.title),
           let folder = imageDirectory(category: category, subcategory: subcategory) {
            let image = folder.appendingPathComponent(card.title + ".png", isDirectory: false)
            if FileManager.default.fileExists(atPath: image.path) { return image }
        }
        guard let relativePath = card.image else { return nil }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "Images", !parts[1].isEmpty,
              parts[1].lowercased().hasSuffix(".png") else { return nil }
        return images.appendingPathComponent(String(parts[1]), isDirectory: false)
    }

    private func imageDirectory(category: String, subcategory: String) -> URL? {
        guard Self.isValidImageName(category), Self.isValidImageName(subcategory) else {
            return nil
        }
        return images.appendingPathComponent(category, isDirectory: true)
            .appendingPathComponent(subcategory, isDirectory: true)
    }

    static func isValidImageName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains(":")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }
}
