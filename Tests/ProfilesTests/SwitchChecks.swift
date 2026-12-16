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

func checkSwitches(_ data: Data) throws {
    try temporaryStore(data) { file, store, dock in
        let initial = store.profiles
        for index in 1...100 {
            try store.toggle(using: dock)
            let expected: ProfileID = index.isMultiple(of: 2) ? .personal : .work
            let reopened = try ProfileStore(file: file, currentDock: { throw Fault.write })
            try check(reopened.profiles.active == expected)
            try check(!reopened.profiles.needsRecovery)
            try check(try PinnedApp.readDock(dock.data) == initial[expected].apps)
        }
        try check(try NSDictionary(dictionary: dictionary(data)).isEqual(to: dictionary(dock.data)))
        print("100 simulated switches passed, \(initial.personal.apps.count) pins")
    }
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
