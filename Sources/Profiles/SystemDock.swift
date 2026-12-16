import AppKit
import Darwin

public enum DockFailure: LocalizedError {
    case preferences, notReady, restart, backup

    public var errorDescription: String? {
        switch self {
        case .preferences: "Не удалось синхронизировать закреплённые приложения."
        case .notReady: "Не удалось подтвердить запуск Dock. Проверьте его перед повторной попыткой."
        case .restart: "Система не разрешила перезапустить Dock."
        case .backup: "Не удалось проверить исходную копию Dock. Переключение остановлено."
        }
    }
}

// Read and write the same user/host scope. Never import an entire preferences domain.
public final class SystemDock: DockBackend {
    private let domain: CFString
    private let key = "persistent-apps" as CFString
    private let backup: URL
    private let refresh: () throws -> Void
    private let ready: () throws -> Void
    private let resolveApp: (PinnedApp) throws -> PinnedApp
    private let persistedSnapshot: (() throws -> Data)?
    private var refreshed = false
    public private(set) var outgoingPins: Data?

    public convenience init(backup: URL) {
        let process = DockProcess()
        let plist = URL.homeDirectory.appending(path: "Library/Preferences/com.apple.dock.plist")
        self.init(domain: "com.apple.dock", backup: backup, refresh: process.restart,
                  ready: process.waitUntilReady, resolve: Self.installedApp,
                  persistedSnapshot: { try Data(contentsOf: plist) })
    }

    // Package tests use a unique preferences domain and a simulated process.
    package init(domain: String, backup: URL, refresh: @escaping () throws -> Void,
                 ready: @escaping () throws -> Void, resolve: @escaping (PinnedApp) throws -> PinnedApp,
                 persistedSnapshot: (() throws -> Data)? = nil) {
        self.domain = domain as CFString
        self.backup = backup
        self.refresh = refresh
        self.ready = ready
        self.resolveApp = resolve
        self.persistedSnapshot = persistedSnapshot
    }

    private func synchronize() throws {
        guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        else { throw DockFailure.preferences }
    }

    public func snapshot() throws -> Data {
        try synchronize()
        guard let tiles = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser,
                                                kCFPreferencesAnyHost) as? [[String: Any]]
        else { throw DockFailure.preferences }
        return try PropertyListSerialization.data(fromPropertyList: ["persistent-apps": tiles],
                                                   format: .binary, options: 0)
    }

    private static func installedApp(_ app: PinnedApp) throws -> PinnedApp {
        func matches(_ url: URL) -> Bool {
            url.isFileURL && Bundle(url: url)?.bundleIdentifier == app.id
        }
        if matches(app.url) { return app }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.id),
              matches(url) else { throw SwitchError.unavailable(app.name) }
        return PinnedApp(id: app.id, name: app.name, url: url)
    }

    public func resolve(_ app: PinnedApp) throws -> PinnedApp { try resolveApp(app) }
    public func verifyReady() throws { try ready() }

    public func verifyPins(_ expected: [PinnedApp]) throws {
        try waitForPins(expected, stage: "после запуска Dock", requireStable: refreshed)
        refreshed = false
    }

    private func preserveOriginal(_ pins: Data) throws {
        do {
            if !FileManager.default.fileExists(atPath: backup.path) {
                try pins.write(to: backup, options: .withoutOverwriting)
                guard try Data(contentsOf: backup) == pins else { throw DockFailure.backup }
            }
            _ = try DockPins(snapshot: Data(contentsOf: backup))
        } catch { throw DockFailure.backup }
    }

    package static func settledSnapshot(expecting expected: [PinnedApp], read: () throws -> Data) throws -> Data {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            let data = try read()
            let pins = try DockPins(snapshot: data)
            guard pins.apps.samePins(as: expected) else { throw SwitchError.conflict }
            if !pins.hasUnresolvedTiles || ContinuousClock.now >= deadline { return data }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    // A separate read has reduced persistence lag in measurements on macOS 27.
    // Its result is never used to authorize a restart. No tile data goes into argv.
    private func queryPreferenceType() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        task.arguments = ["read-type", domain as String, key as String]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        do { try task.run() } catch { return }
        if done.wait(timeout: .now() + .milliseconds(200)) == .timedOut && task.isRunning {
            task.terminate()
        }
    }

    private func waitForFile(_ target: [PinnedApp], previous: [PinnedApp], read: () throws -> Data) throws {
        let start = ContinuousClock.now
        var delay = 0.05
        var queried = false
        while true {
            let disk = try PinnedApp.readDock(read())
            let matched = disk.samePins(as: target)
            if !matched && !queried && disk.samePins(as: previous) {
                queried = true
                queryPreferenceType()
                continue
            }
            if matched || ContinuousClock.now - start >= .milliseconds(1500) {
                guard try PinnedApp.readDock(snapshot()).samePins(as: target) else { throw SwitchError.conflict }
                if matched { return }
                guard disk.samePins(as: previous), ContinuousClock.now - start < .seconds(12) else {
                    throw SwitchError.mismatch(stage: "в файле настроек перед перезапуском Dock",
                                               detail: disk.differenceDescription(expected: target))
                }
            }
            Thread.sleep(forTimeInterval: delay)
            delay = min(delay * 2, 0.25)
        }
    }

    public func replacePins(_ pins: Data, expecting: [PinnedApp]) throws {
        let target = try DockPins(snapshot: pins)
        let root = try PropertyListSerialization.propertyList(from: pins, format: nil)
        guard let tiles = (root as? [String: Any])?["persistent-apps"] as? [[String: Any]],
              !CFPreferencesAppValueIsForced(key, domain) else { throw DockFailure.preferences }
        let current = try (domain as String == "com.apple.dock" ? Self.settledSnapshot(expecting: expecting, read: snapshot) : snapshot())
        guard try PinnedApp.readDock(current).samePins(as: expecting) else { throw SwitchError.conflict }
        // Check access before changing preferences. Never write the plist directly.
        if let persistedSnapshot { _ = try PinnedApp.readDock(persistedSnapshot()) }
        try preserveOriginal(current)
        try ready()
        guard try PinnedApp.readDock(snapshot()).samePins(as: expecting) else { throw SwitchError.conflict }
        CFPreferencesSetValue(key, tiles as CFArray, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        try synchronize()
        try waitForPins(target.apps, stage: "при записи настроек")
        // CFPreferences can already return the new order while the file still has the old one.
        if let persistedSnapshot {
            try waitForFile(target.apps, previous: expecting, read: persistedSnapshot)
        }
        try refresh()
        outgoingPins = current
        refreshed = true
    }
}

// Check promptly during a normal restart, then back off for a slow launch.
package func dockPollInterval(elapsed: Duration) -> TimeInterval {
    elapsed < .seconds(1) ? 0.025 : 0.1
}

// Used on a worker thread only. Polling stops as soon as the new Dock is ready.
private final class DockProcess {
    private var previousPID: pid_t?

    private func runningDock() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            $0.executableURL?.path == "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"
                && $0.processIdentifier > 1 && !$0.isTerminated && $0.isFinishedLaunching
        }
    }

    func restart() throws {
        guard let app = runningDock() else { throw DockFailure.notReady }
        let pid = app.processIdentifier
        guard kill(pid, SIGTERM) == 0 else { throw DockFailure.restart }
        previousPID = pid
    }

    func waitUntilReady() throws {
        let start = ContinuousClock.now
        let deadline = start + .seconds(8)
        repeat {
            if let app = runningDock(), app.processIdentifier != previousPID {
                previousPID = nil
                return
            }
            Thread.sleep(forTimeInterval: dockPollInterval(elapsed: ContinuousClock.now - start))
        } while ContinuousClock.now < deadline
        throw DockFailure.notReady
    }
}
