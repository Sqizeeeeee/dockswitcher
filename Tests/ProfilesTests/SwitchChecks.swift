import Foundation
import Profiles

private enum Fault: Error { case write, timeout }

private final class CopyDock: DockBackend {
    var data: Data
    var writes = 0
    var failWrite: Int?
    var timeout = false
    var ignoreWrite = false
    var unavailable: String?
    var beforeWrite: (() throws -> Void)?
    var staleReads: Set<Int> = []
    var oldSnapshot: Data?
    var outgoingPins: Data? { oldSnapshot }
    var readsAfterWrite = 0

    init(_ data: Data) { self.data = data }
    func snapshot() -> Data {
        if let oldSnapshot {
            readsAfterWrite += 1
            if writes == 1 && staleReads.contains(readsAfterWrite) { return oldSnapshot }
        }
        return data
    }
    func resolve(_ app: PinnedApp) throws -> PinnedApp {
        if app.id == unavailable { throw SwitchError.unavailable(app.name) }
        return app
    }
    func replacePins(_ pins: Data, expecting: [PinnedApp]) throws {
        try beforeWrite?()
        guard try PinnedApp.readDock(data) == expecting else { throw SwitchError.conflict }
        writes += 1
        if writes == failWrite { throw Fault.write }
        if ignoreWrite { return }
        oldSnapshot = data
        readsAfterWrite = 0
        let incoming = try dictionary(pins)
        try check(Set(incoming.keys) == ["persistent-apps"])
        var root = try dictionary(data)
        root["persistent-apps"] = incoming["persistent-apps"]
        data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
    }
    func verifyReady() throws {
        if timeout {
            timeout = false
            throw Fault.timeout
        }
    }
}

private func dictionary(_ data: Data) throws -> [String: Any] {
    guard let root = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { throw ProfileError.invalidProfile }
    return root
}

private func temporaryStore(_ data: Data, run: (URL, inout ProfileStore, CopyDock) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("profiles.json")
    var store = try ProfileStore(file: file, currentDock: { data })
    var draft = store.profiles
    draft.work.apps.reverse()
    try store.save(draft)
    try run(file, &store, CopyDock(data))
}

// Model detection lag independently of machine load and actual Dock launch time.
func checkDockPolling() throws {
    var poll = Duration.zero
    var worst = Duration.zero
    for ms in 0...1000 {
        let ready = Duration.milliseconds(ms)
        if poll < ready {
            poll += .seconds(dockPollInterval(elapsed: poll))
        }
        try check(poll >= ready)
        worst = max(worst, poll - ready)
    }
    try check(worst <= .milliseconds(25))
    try check(dockPollInterval(elapsed: .seconds(1)) == 0.1)
}

func checkSwitches(_ data: Data) throws {
    try temporaryStore(data) { file, store, dock in
        let initial = store.profiles
        var timings = [Duration]()
        for index in 1...100 {
            let elapsed = try ContinuousClock().measure { try store.toggle(using: dock) }
            timings.append(elapsed)
            let expected: ProfileID = index.isMultiple(of: 2) ? .personal : .work
            let reopened = try ProfileStore(file: file, currentDock: { throw Fault.write })
            try check(reopened.profiles.active == expected)
            try check(!reopened.profiles.needsRecovery)
            try check(try PinnedApp.readDock(dock.data) == initial[expected].apps)
        }
        try check(try NSDictionary(dictionary: dictionary(data)).isEqual(to: dictionary(dock.data)))
        print("100 simulated switches passed, \(initial.personal.apps.count) pins")
        timings.sort()
        print("Simulated toggle (no Dock restart): median \((timings[49] + timings[50]) / 2), p95 \(timings[94])")
    }
}

func checkTileCache() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let app = dir.appendingPathComponent("Second.app", isDirectory: true)
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = try dictionary(sampleDock())
    guard var tiles = root["persistent-apps"] as? [[String: Any]],
          var info = tiles[1]["tile-data"] as? [String: Any] else { throw ProfileError.invalidProfile }
    info["book"] = try app.bookmarkData()
    info["file-data"] = ["_CFURLString": app.absoluteString]
    tiles[1]["tile-data"] = info
    tiles[0]["GUID"] = 41
    tiles[1]["GUID"] = 42
    let source = try PropertyListSerialization.data(fromPropertyList: ["persistent-apps": tiles],
                                                     format: .binary, options: 0)
    let dock = CopyDock(source)
    let file = dir.appendingPathComponent("profiles.json")
    var store = try ProfileStore(file: file, currentDock: dock.snapshot)
    var draft = store.profiles
    draft.work.apps.removeLast()
    try store.save(draft)
    try store.toggle(using: dock)
    let short = dock.data
    try store.toggle(using: dock)
    try check(try NSDictionary(dictionary: dictionary(source)).isEqual(to: dictionary(dock.data)))

    // Saving clears the cache, so the next return must build a minimal tile.
    try store.toggle(using: dock)
    try store.save(store.profiles)
    try store.toggle(using: dock)
    let minimal = dock.data
    try check(try PinnedApp.readDock(minimal) == draft.personal.apps)
    try check(try !NSDictionary(dictionary: dictionary(source)).isEqual(to: dictionary(minimal)))
    var reads = 0
    let settled = try SystemDock.settledSnapshot(expecting: draft.personal.apps) {
        reads += 1
        return reads == 1 ? minimal : source
    }
    try check(reads == 2 && settled == source)
    try expectError(SwitchError.self) {
        try SystemDock.settledSnapshot(expecting: draft.personal.apps) { short }
    }
    print("Tile reuse, cache invalidation and metadata checks passed")
}

func checkFailures() throws {
    let data = try sampleDock()
    try temporaryStore(data) { _, store, dock in
        dock.staleReads = [1, 2]
        try store.toggle(using: dock)
        try check(store.profiles.active == .work && !store.profiles.needsRecovery)
        try check(dock.writes == 1 && dock.readsAfterWrite >= 3)
    }
    try temporaryStore(data) { file, store, dock in
        var second = try ProfileStore(file: file, currentDock: { throw Fault.write })
        var blocked = false
        dock.beforeWrite = {
            let pending = try ProfileStore(file: file, currentDock: { throw Fault.write })
            try check(pending.profiles.needsRecovery && pending.profiles.active == .personal)
            do { try second.toggle(using: CopyDock(data)) }
            catch SwitchError.busy { blocked = true }
        }
        try store.toggle(using: dock)
        try check(blocked && dock.writes == 1)
        try expectError(ProfileError.self) { try second.toggle(using: dock) }
        try check(dock.writes == 1)
    }
    try temporaryStore(data) { file, store, dock in
        let original = store.profiles
        dock.unavailable = original.work.apps[0].id
        try expectError(SwitchError.self) { try store.toggle(using: dock) }
        try check(dock.writes == 0)
        dock.unavailable = nil
        dock.failWrite = 1
        try expectError(Fault.self) { try store.toggle(using: dock) }
        try check(store.profiles == original && dock.data == data)
        dock.ignoreWrite = true
        do {
            try store.toggle(using: dock)
            try check(false)
        } catch SwitchError.mismatch(let stage, let detail) {
            try check(stage.contains("Dock") && detail.contains("First") && detail.contains("Second"))
        }
        try check(store.profiles == original)
        dock.ignoreWrite = false
        dock.timeout = true
        try expectError(Fault.self) { try store.toggle(using: dock) }
        try check(store.profiles == original)
        try check(try PinnedApp.readDock(dock.data) == original.personal.apps)

        // Simulate a failed rollback followed by closing and reopening the app.
        dock.timeout = true
        dock.failWrite = dock.writes + 2
        try expectError(SwitchError.self) { try store.toggle(using: dock) }
        var reopened = try ProfileStore(file: file, currentDock: { throw Fault.write })
        try check(reopened.profiles.needsRecovery && reopened.profiles.active == .personal)
        try expectError(SwitchError.self) { try reopened.save(original) }
        try expectError(SwitchError.self) { try reopened.toggle(using: dock) }
        let interrupted = dock.data
        var root = try dictionary(data)
        root["persistent-apps"] = (root["persistent-apps"] as? [[String: Any]])?.prefix(1).map { $0 }
        dock.data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        let changed = dock.data
        try expectError(SwitchError.self) { try reopened.recover(using: dock) }
        try check(dock.data == changed && reopened.profiles.needsRecovery)
        dock.data = interrupted
        try reopened.recover(using: dock)
        try check(reopened.profiles == original)
        try check(try PinnedApp.readDock(dock.data) == original.personal.apps)

        dock.data = changed
        try reopened.toggle(using: dock)
        try reopened.toggle(using: dock)
        try check(try PinnedApp.readDock(dock.data) == PinnedApp.readDock(changed))
    }
}
