import Foundation
import Darwin

public enum ProfileError: LocalizedError {
    case invalidTile(Int), invalidProfile, unknownFormat, changedOnDisk

    public var errorDescription: String? {
        switch self {
        case .invalidTile(let index): "Не удалось прочитать значок №\(index). Импорт отменён."
        case .invalidProfile: "Проверьте название, список приложений и повторы в профиле."
        case .unknownFormat: "Версия файла профилей не поддерживается."
        case .changedOnDisk: "Файл изменился на диске. Откройте редактор заново."
        }
    }
}

public struct PinnedApp: Sendable, Codable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let url: URL

    public init(id: String, name: String, url: URL) {
        self.id = id
        self.name = name
        self.url = url
    }

    var valid: Bool {
        !id.isEmpty && !name.isEmpty && url.isFileURL && url.pathExtension.lowercased() == "app"
    }

    public static func readDock(_ data: Data) throws -> [Self] {
        let root = try PropertyListSerialization.propertyList(from: data, format: nil)
        guard let tiles = (root as? [String: Any])?["persistent-apps"] as? [[String: Any]],
              !tiles.isEmpty else { throw ProfileError.invalidProfile }

        var ids = Set<String>()
        return try tiles.enumerated().map { index, tile in
            guard tile["tile-type"] as? String == "file-tile",
                  let info = tile["tile-data"] as? [String: Any],
                  let id = info["bundle-identifier"] as? String,
                  let name = info["file-label"] as? String,
                  let file = info["file-data"] as? [String: Any],
                  let path = file["_CFURLString"] as? String,
                  let url = URL(string: path) else { throw ProfileError.invalidTile(index + 1) }
            let app = Self(id: id, name: name, url: url)
            guard app.valid, ids.insert(id).inserted else { throw ProfileError.invalidTile(index + 1) }
            return app
        }
    }
}

public struct Profile: Sendable, Codable, Equatable {
    public var name: String
    public var symbol: String
    public var apps: [PinnedApp]
}

public struct Profiles: Sendable, Codable, Equatable {
    private var version = 1
    // Optional fields keep files saved by the first editor readable.
    var selected: ProfileID?
    var lastApplied: [PinnedApp]?
    var pending: PendingSwitch?
    public var active: ProfileID { selected ?? .personal }
    public var needsRecovery: Bool { pending != nil }
    public var personal: Profile
    public var work: Profile

    public init(currentDock: Data) throws {
        let apps = try PinnedApp.readDock(currentDock)
        lastApplied = apps
        self.personal = Profile(name: "Личный", symbol: "house", apps: apps)
        self.work = Profile(name: "Рабочий", symbol: "briefcase", apps: apps)
    }

    public func validate() throws {
        guard version == 1 else { throw ProfileError.unknownFormat }
        for profile in [personal, work] {
            guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !profile.symbol.isEmpty, !profile.apps.isEmpty,
                  profile.apps.allSatisfy(\.valid),
                  Set(profile.apps.map(\.id)).count == profile.apps.count
            else { throw ProfileError.invalidProfile }
        }
    }
}

public struct ProfileStore: Sendable {
    private let file: URL
    private var original: Data?
    // One verified outgoing list suffices for two profiles. Never persisted.
    var previousTiles: Data?
    public private(set) var profiles: Profiles

    public init(file: URL, currentDock: () throws -> Data) throws {
        self.file = file
        do {
            let data = try Data(contentsOf: file)
            profiles = try JSONDecoder().decode(Profiles.self, from: data)
            original = data
        } catch CocoaError.fileReadNoSuchFile {
            profiles = try Profiles(currentDock: currentDock())
        }
        try profiles.validate()
    }

    public mutating func save(_ draft: Profiles) throws {
        guard !profiles.needsRecovery, !draft.needsRecovery else { throw SwitchError.recoveryRequired }
        let lock = try acquireLock()
        defer { close(lock) }
        try persist(draft)
        previousTiles = nil
    }

    // Lock a stable sidecar because atomic writes replace the JSON file's inode.
    func acquireLock() throws -> Int32 {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let fd = open(file.appendingPathExtension("lock").path,
                      O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK { throw SwitchError.busy }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    func checkRevision() throws {
        if let original {
            guard try Data(contentsOf: file) == original else { throw ProfileError.changedOnDisk }
        }
    }

    mutating func persist(_ draft: Profiles) throws {
        try draft.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(draft)
        if original != nil {
            try checkRevision()
            try bytes.write(to: file, options: .atomic)
        } else {
            try bytes.write(to: file, options: .withoutOverwriting)
        }
        original = bytes
        profiles = draft
    }
}
