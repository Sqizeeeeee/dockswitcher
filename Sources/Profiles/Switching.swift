import Foundation

public enum ProfileID: String, Codable, Sendable {
    case personal, work
    var other: Self { self == .personal ? .work : .personal }
}

struct PendingSwitch: Sendable, Codable, Equatable {
    let before: Data
    let target: [PinnedApp]
}

public enum SwitchError: LocalizedError, Equatable {
    case busy, recoveryRequired, conflict, verificationFailed, unavailable(String)
    case mismatch(stage: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .busy: "Другая операция с профилями ещё не завершена."
        case .recoveryRequired: "Переключение не завершено. Сохранение заблокировано до восстановления."
        case .conflict: "Раскладка изменилась во время операции. Автоматическая замена остановлена."
        case .verificationFailed: "Не удалось подготовить список приложений. Dock не изменён."
        case .mismatch(let stage, let detail): "Порядок приложений не подтвердился \(stage). \(detail)"
        case .unavailable(let name): "Приложение «\(name)» недоступно."
        }
    }
}

// A backend can only replace pinned tiles. It must compare the expected list
// before writing and wait for readiness before returning from verifyReady().
public protocol DockBackend: AnyObject {
    var outgoingPins: Data? { get }
    func snapshot() throws -> Data
    func resolve(_ app: PinnedApp) throws -> PinnedApp
    func replacePins(_ pins: Data, expecting: [PinnedApp]) throws
    func verifyReady() throws
    func verifyPins(_ expected: [PinnedApp]) throws
}

extension DockBackend {
    public var outgoingPins: Data? { nil }

    public func verifyPins(_ expected: [PinnedApp]) throws {
        try waitForPins(expected, stage: "после запуска Dock")
    }

    // A previous order can still be visible while preferences propagate.
    // Never repeat a write or restart the process from the read-back loop.
    func waitForPins(_ expected: [PinnedApp], stage: String, requireStable: Bool = false) throws {
        let deadline = ContinuousClock.now + .milliseconds(1500)
        var matched = false
        var delay = 0.05
        while true {
            let actual = try PinnedApp.readDock(snapshot())
            let matches = actual.samePins(as: expected)
            if matches && (!requireStable || matched) { return }
            if ContinuousClock.now >= deadline {
                let detail = actual.differenceDescription(expected: expected)
                throw SwitchError.mismatch(stage: stage, detail: detail)
            }
            matched = matches
            Thread.sleep(forTimeInterval: matches ? 0.08 : delay)
            delay = min(delay * 2, 0.25)
        }
    }
}

// Dock may localize file-label or normalize a trailing slash after launch.
// Keep distinct installations of the same bundle distinguishable by path.
extension Array where Element == PinnedApp {
    func differenceDescription(expected: Self) -> String {
        if count != expected.count {
            return "Ожидалось значков: \(expected.count). Получено: \(count)."
        }
        for (index, pair) in zip(self, expected).enumerated() {
            let (found, wanted) = pair
            if found.id != wanted.id {
                return "На месте №\(index + 1) ожидалось «\(wanted.name)», получено «\(found.name)»."
            }
            if found.url.standardizedFileURL.path != wanted.url.standardizedFileURL.path {
                return "У «\(wanted.name)» изменился путь к приложению."
            }
        }
        return "Список ещё меняется."
    }

    func samePins(as other: Self) -> Bool {
        elementsEqual(other) {
            $0.id == $1.id && $0.url.standardizedFileURL.path == $1.url.standardizedFileURL.path
        }
    }
}

public struct DockPins {
    private let tiles: [[String: Any]]
    public let apps: [PinnedApp]

    public init(snapshot: Data) throws {
        apps = try PinnedApp.readDock(snapshot)
        let root = try PropertyListSerialization.propertyList(from: snapshot, format: nil)
        guard let list = (root as? [String: Any])?["persistent-apps"] as? [[String: Any]]
        else { throw ProfileError.invalidProfile }
        tiles = list
    }

    // The minimal tiles made in replacing(with:) acquire metadata after launch.
    var hasUnresolvedTiles: Bool {
        tiles.contains { tile in
            guard tile["GUID"] == nil, let data = tile["tile-data"] as? [String: Any] else { return false }
            return data.count == 3 && data["book"] == nil
        }
    }

    public func encoded() throws -> Data {
        try Self.encode(tiles)
    }

    private static func encode(_ tiles: [[String: Any]]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["persistent-apps": tiles],
                                           format: .binary, options: 0)
    }

    private static func bookmarkMatches(_ book: Data, _ expected: URL) -> Bool {
        var stale = false
        let url = try? URL(resolvingBookmarkData: book, options: [.withoutUI, .withoutMounting],
                           relativeTo: nil, bookmarkDataIsStale: &stale)
        return !stale && url?.standardizedFileURL.path == expected.standardizedFileURL.path
    }

    func replacing(with target: [PinnedApp], cached: DockPins? = nil) throws -> Data {
        var used = Set(tiles.compactMap { $0["GUID"] as? NSNumber })
        let list: [[String: Any]] = target.map { app in
            if let index = apps.firstIndex(where: { $0.id == app.id && $0.url == app.url }) {
                return tiles[index]
            }
            // Prefer live tiles. Only bring back complete system-produced entries
            // for the same installation, and never duplicate a Dock identifier.
            if let cached, let i = cached.apps.firstIndex(of: app),
               let info = cached.tiles[i]["tile-data"] as? [String: Any],
               let book = info["book"] as? Data, !book.isEmpty,
               Self.bookmarkMatches(book, app.url),
               (cached.tiles[i]["GUID"] as? NSNumber).map({ used.insert($0).inserted }) ?? true {
                return cached.tiles[i]
            }
            return ["tile-type": "file-tile", "tile-data": [
                "bundle-identifier": app.id, "file-label": app.name,
                "file-data": ["_CFURLString": app.url.absoluteString, "_CFURLStringType": 15]
            ] as [String: Any]]
        }
        let bytes = try Self.encode(list)
        guard try PinnedApp.readDock(bytes).samePins(as: target) else { throw SwitchError.verificationFailed }
        return bytes
    }
}

extension Profiles {
    public subscript(_ id: ProfileID) -> Profile {
        get { id == .personal ? personal : work }
        set {
            if id == .personal { personal = newValue } else { work = newValue }
        }
    }
}

extension ProfileStore {
    public mutating func toggle(using dock: DockBackend) throws {
        guard !profiles.needsRecovery else { throw SwitchError.recoveryRequired }
        let lock = try acquireLock()
        defer { close(lock) }
        try checkRevision()
        let current = try DockPins(snapshot: dock.snapshot())
        let source = profiles.active
        let destination = source.other
        var next = profiles

        // Never silently discard edits made independently in both places.
        let saved = profiles[source].apps
        if let baseline = profiles.lastApplied, !current.apps.samePins(as: baseline) {
            guard saved.samePins(as: baseline) || saved.samePins(as: current.apps) else { throw SwitchError.conflict }
            next[source].apps = current.apps
        } else if profiles.lastApplied == nil && !saved.samePins(as: current.apps) {
            throw SwitchError.conflict
        }

        let target = try next[destination].apps.map { app in
            let resolved = try dock.resolve(app)
            guard resolved.id == app.id else { throw SwitchError.unavailable(app.name) }
            return resolved
        }
        next[destination].apps = target
        try next.validate()
        next.selected = destination
        let cached = try previousTiles.map { try DockPins(snapshot: $0) }
        let replacement = try current.replacing(with: target, cached: cached)
        try apply(current: current, replacement: replacement, next: next, dock: dock)
        if !current.apps.samePins(as: target) { previousTiles = dock.outgoingPins }
    }

    public mutating func restoreOriginal(_ data: Data, using dock: DockBackend) throws {
        guard !profiles.needsRecovery else { throw SwitchError.recoveryRequired }
        let lock = try acquireLock()
        defer { close(lock) }
        try checkRevision()
        let current = try DockPins(snapshot: dock.snapshot())
        let original = try DockPins(snapshot: data)
        for app in original.apps {
            guard try dock.resolve(app).url == app.url else { throw SwitchError.unavailable(app.name) }
        }
        try apply(current: current, replacement: original.encoded(), next: profiles, dock: dock)
        previousTiles = nil
    }

    private mutating func apply(current: DockPins, replacement: Data, next: Profiles,
                                dock: DockBackend) throws {
        var next = next
        let target = try PinnedApp.readDock(replacement)
        var journal = profiles
        journal.pending = PendingSwitch(before: try current.encoded(), target: target)
        try persist(journal)

        do {
            if !current.apps.samePins(as: target) {
                try dock.replacePins(replacement, expecting: current.apps)
            }
            try verify(dock, expected: target)
            next.lastApplied = target
            try persist(next)
        } catch {
            let failure = error
            do { try restorePending(using: dock) }
            catch { throw SwitchError.recoveryRequired }
            throw failure
        }
    }

    public mutating func recover(using dock: DockBackend) throws {
        let lock = try acquireLock()
        defer { close(lock) }
        try checkRevision()
        try restorePending(using: dock)
    }

    private mutating func restorePending(using dock: DockBackend) throws {
        guard let pending = profiles.pending else { return }
        let previous = try DockPins(snapshot: pending.before)
        let observed = try PinnedApp.readDock(dock.snapshot())
        if !observed.samePins(as: previous.apps) {
            guard observed.samePins(as: pending.target) else { throw SwitchError.conflict }
            try dock.replacePins(previous.encoded(), expecting: observed)
        }
        try verify(dock, expected: previous.apps)
        var restored = profiles
        restored.pending = nil
        try persist(restored)
    }

    private func verify(_ dock: DockBackend, expected: [PinnedApp]) throws {
        try dock.verifyReady()
        try dock.verifyPins(expected)
    }
}
