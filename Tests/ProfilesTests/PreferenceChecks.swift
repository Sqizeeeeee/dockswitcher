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
    // Simulate the old process publishing its shorter list during restart.
    var shortened = store.profiles
    shortened.personal.apps.removeLast(min(6, original.count - 1))
    try store.save(shortened)
    try store.toggle(using: dock)
    let beforeReturn = store.profiles
    let shortSnapshot = try dock.snapshot()
    let shorter = try PropertyListSerialization.propertyList(from: shortSnapshot, format: nil)
    guard let oldTiles = (shorter as? [String: Any])?["persistent-apps"] as? [[String: Any]]
    else { throw DockFailure.preferences }
    var restarts = 0
    let reverting = SystemDock(domain: domain, backup: backup, refresh: {
        restarts += 1
        try check(try PinnedApp.readDock(dock.snapshot()) == original)
        CFPreferencesSetValue("persistent-apps" as CFString, oldTiles as CFArray, domain as CFString,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        try check(CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost))
    }, ready: {}, resolve: { $0 })
    do {
        try store.restoreOriginal(firstBackup, using: reverting)
        try check(false)
    } catch SwitchError.mismatch(let stage, let detail) {
        try check(stage == "после запуска Dock" && restarts == 1)
        print("Simulated reversion: \(detail)")
    }
    try check(store.profiles == beforeReturn)
    try check(try PinnedApp.readDock(dock.snapshot()) == shortened.personal.apps)
    // The disk never catches up. Only the rollback to the short list may restart.
    var rollbackRestarts = 0
    let stuck = SystemDock(domain: domain, backup: backup, refresh: {
        try check(try PinnedApp.readDock(dock.snapshot()) == shortened.personal.apps)
        rollbackRestarts += 1
    }, ready: {}, resolve: { $0 }, persistedSnapshot: { shortSnapshot })
    do {
        try store.restoreOriginal(firstBackup, using: stuck)
        try check(false)
    } catch SwitchError.mismatch(let stage, _) {
        try check(stage.contains("в файле") && rollbackRestarts == 1)
    }
    try check(store.profiles == beforeReturn)
    // A competing writer restores the previous order with a new tile property.
    // CFPreferences and disk temporarily disagree despite matching pin identities.
    var changedTiles = oldTiles
    changedTiles[0]["test-marker"] = "external"
    var overwritten = false
    var unexpectedRestarts = 0
    let competing = SystemDock(domain: domain, backup: backup, refresh: {
        unexpectedRestarts += 1
    }, ready: {}, resolve: { $0 }, persistedSnapshot: {
        if !overwritten, try PinnedApp.readDock(dock.snapshot()) == original {
            overwritten = true
            CFPreferencesSetValue("persistent-apps" as CFString, changedTiles as CFArray, domain as CFString,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            try check(CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost))
        }
        return shortSnapshot
    })
    try expectError(SwitchError.self) { try store.restoreOriginal(firstBackup, using: competing) }
    try check(overwritten && unexpectedRestarts == 0 && store.profiles == beforeReturn)
    let afterConflict = try PropertyListSerialization.propertyList(from: dock.snapshot(), format: nil)
    let remaining = (afterConflict as? [String: Any])?["persistent-apps"] as? [[String: Any]]
    try check(remaining?.first?["test-marker"] as? String == "external")
    print("Pre-restart external changes preserved")
    // Two stale disk reads after CFPreferences has already accepted the target.
    var stale = 2
    var launches = 0
    let delayed = SystemDock(domain: domain, backup: backup, refresh: {
        try check(stale == 0)
        launches += 1
    }, ready: {}, resolve: { $0 }, persistedSnapshot: {
        let current = try dock.snapshot()
        if try PinnedApp.readDock(current) == original && stale > 0 {
            stale -= 1
            return shortSnapshot
        }
        return current
    })
    try store.toggle(using: delayed)
    try check(launches == 1 && store.profiles.active == .work)
    try check(try PinnedApp.readDock(dock.snapshot()) == original)
    print("Delayed and stalled disk persistence checks passed")
    var reset = store.profiles
    reset.personal.apps = original
    try store.save(reset)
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
