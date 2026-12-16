import AppKit
import Profiles

func checkPreferences(_ data: Data) throws {
    let domain = "local.dockswitcher.check." + UUID().uuidString
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
    let backup = dir.appendingPathComponent("original.plist")
    let defaults = UserDefaults.standard
    defer {
        defaults.removePersistentDomain(forName: domain)
        defaults.synchronize()
        try? FileManager.default.removeItem(at: dir)
    }
    let raw = try PropertyListSerialization.propertyList(from: data, format: nil)
    guard let pins = (raw as? [String: Any])?["persistent-apps"] else { throw DockFailure.preferences }
    defaults.setPersistentDomain(["persistent-apps": pins, "autohide": true, "tilesize": 43], forName: domain)
    try check(defaults.synchronize())
    var reloads = 0
    var fail = false
    let dock = SystemDock(domain: domain, backup: backup, refresh: {
        reloads += 1
    }, ready: {
        if fail && reloads == 1 { fail = false; throw DockFailure.notReady }
    }, resolve: { $0 })
    var store = try ProfileStore(file: dir.appendingPathComponent("profiles.json"), currentDock: dock.snapshot)
    let original = store.profiles.personal.apps
    // A translated label is not a reason to restart Dock.
    var localized = store.profiles
    let first = original[0]
    localized.work.apps[0] = PinnedApp(id: first.id, name: "Другое название", url: first.url)
    try store.save(localized)
    try store.toggle(using: dock)
    try check(reloads == 0)
    var draft = store.profiles
    draft.work.apps = original
    draft.personal.apps.reverse()
    try store.save(draft)
    fail = true
    try expectError(DockFailure.self) { try store.toggle(using: dock) }
    try check(reloads == 2 && store.profiles.active == .work)
    try check(try PinnedApp.readDock(dock.snapshot()) == original)
    let firstBackup = try Data(contentsOf: backup)
    try check(try PinnedApp.readDock(firstBackup) == original)
    try store.toggle(using: dock)
    try check(try PinnedApp.readDock(dock.snapshot()) == Array(original.reversed()))
    try store.restoreOriginal(firstBackup, using: dock)
    try check(store.profiles.personal.apps == Array(original.reversed()))
    try check(try PinnedApp.readDock(dock.snapshot()) == original)
    try store.toggle(using: dock)
    try check(try Data(contentsOf: backup) == firstBackup)
    let saved = defaults.persistentDomain(forName: domain)
    try check(saved?["autohide"] as? Bool == true && saved?["tilesize"] as? Int == 43)
    var expanded = store.profiles
    expanded.personal.apps.append(PinnedApp(id: "test.extra", name: "Extra",
                                            url: URL(fileURLWithPath: "/Applications/Extra.app")))
    try store.save(expanded)
    try store.toggle(using: dock)
    try check(try PinnedApp.readDock(dock.snapshot()).last?.id == "test.extra")
    try store.toggle(using: dock)
    try Data("damaged".utf8).write(to: backup)
    try expectError(DockFailure.self) { try store.toggle(using: dock) }
    try check(try PinnedApp.readDock(dock.snapshot()) == original)
    print("Isolated preferences, backup and rollback passed")
}

func inspectLiveDock() throws {
    let dock = SystemDock(backup: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try dock.verifyReady()
    let apps = try PinnedApp.readDock(dock.snapshot())
    for app in apps { _ = try dock.resolve(app) }
    print("Read-only Dock check passed, \(apps.count) installed apps")
}
