import Foundation
import Profiles

private enum Failure: Error { case invalidFixture, checkFailed(UInt), expectedError(UInt) }

func check(_ condition: Bool, line: UInt = #line) throws {
    guard condition else { throw Failure.checkFailed(line) }
}

private func unwrap<T>(_ value: T?) throws -> T {
    guard let value else { throw Failure.invalidFixture }
    return value
}

func expectError<E: Error, T>(_ type: E.Type, line: UInt = #line, _ operation: () throws -> T) throws {
    do { _ = try operation() }
    catch is E { return }
    throw Failure.expectedError(line)
}

func sampleDock() throws -> Data {
    let tiles: [[String: Any]] = ["First", "Second"].map { name in
        ["tile-type": "file-tile", "tile-data": [
            "bundle-identifier": "test." + name, "file-label": name,
            "file-data": ["_CFURLString": "file:///Applications/" + name + ".app/"]
        ] as [String: Any]]
    }
    return try PropertyListSerialization.data(fromPropertyList: ["persistent-apps": tiles, "autohide": true],
                                               format: .binary, options: 0)
}

func importAndEdit() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("profiles.json")
    var store = try ProfileStore(file: file, currentDock: sampleDock)
    var draft = store.profiles
    try check(!FileManager.default.fileExists(atPath: file.path))
    try check(draft.personal.apps == draft.work.apps)
    try check(draft.personal.apps.map(\.id) == ["test.First", "test.Second"])
    draft.work.name = "Код"
    draft.work.apps.reverse()
    try store.save(draft)
    let loaded = try ProfileStore(file: file, currentDock: { throw ProfileError.invalidProfile })
    try check(loaded.profiles == draft)
    let saved = try Data(contentsOf: file)
    try check(!String(decoding: saved, as: UTF8.self).contains("autohide"))
    draft.personal.apps.append(draft.personal.apps[0])
    try expectError(ProfileError.self) { try store.save(draft) }
    try check(try Data(contentsOf: file) == saved)
    let damaged = Data("broken".utf8)
    try damaged.write(to: file)
    try expectError(ProfileError.self) { try store.save(loaded.profiles) }
    try expectError(DecodingError.self) { try ProfileStore(file: file, currentDock: sampleDock) }
    try check(try Data(contentsOf: file) == damaged)
}

func unsupportedTilesAbortImport() throws {
    let raw = try sampleDock()
    var root = try unwrap(PropertyListSerialization.propertyList(from: raw, format: nil) as? [String: Any])
    var list = try unwrap(root["persistent-apps"] as? [[String: Any]])
    list.append(["tile-type": "spacer-tile"])
    root["persistent-apps"] = list
    let modified = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
    try expectError(ProfileError.self) { try PinnedApp.readDock(modified) }
}

func checkEditor() throws {
    var draft = try Profiles(currentDock: sampleDock())
    let original = draft.work.apps
    let extra = PinnedApp(id: "test.extra", name: "Extra", url: URL(fileURLWithPath: "/Applications/Extra.app"))
    draft.personal.insert([extra, extra], at: 1)
    try check(draft.personal.apps == [original[0], extra, original[1]])
    draft.personal.insert([original[0]], at: 3)
    try check(draft.personal.apps == [extra, original[1], original[0]])
    draft.personal.insert([original[0]], at: 0)
    try check(draft.personal.apps == [original[0], extra, original[1]])
    try check(draft.work.apps == original)
    draft.work.setPinned(extra, true)
    draft.work.setPinned(extra, true)
    try check(draft.work.apps == original + [extra])
    for app in draft.work.apps { draft.work.setPinned(app, false) }
    try check(draft.work.apps == [extra])
    try check(draft.personal.apps.count == 3)
    try draft.validate()
}

@main
struct ProfileChecks {
    static func main() throws {
        try importAndEdit()
        try checkEditor()
        try unsupportedTilesAbortImport()
        let snapshot = try CommandLine.arguments.dropFirst().first.map {
            try Data(contentsOf: URL(fileURLWithPath: $0))
        } ?? sampleDock()
        try checkDockPolling()
        try checkTileCache()
        try checkSwitches(snapshot)
        try checkFailures()
        try checkPreferences(snapshot)
        if ProcessInfo.processInfo.environment["DOCKSWITCHER_INSPECT"] == "1" {
            try inspectLiveDock()
        }
        print("Profile checks passed")
    }
}
