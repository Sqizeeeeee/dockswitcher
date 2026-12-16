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
    private var refreshed = false

    public convenience init(backup: URL) {
        let process = DockProcess()
        self.init(domain: "com.apple.dock", backup: backup, refresh: process.restart,
                  ready: process.waitUntilReady, resolve: Self.installedApp)
    }

    // Package tests use a unique preferences domain and a simulated process.
    package init(domain: String, backup: URL, refresh: @escaping () throws -> Void,
                 ready: @escaping () throws -> Void, resolve: @escaping (PinnedApp) throws -> PinnedApp) {
        self.domain = domain as CFString
        self.backup = backup
        self.refresh = refresh
        self.ready = ready
        self.resolveApp = resolve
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

    public func replacePins(_ pins: Data, expecting: [PinnedApp]) throws {
        let target = try DockPins(snapshot: pins)
        let root = try PropertyListSerialization.propertyList(from: pins, format: nil)
        guard let tiles = (root as? [String: Any])?["persistent-apps"] as? [[String: Any]],
              !CFPreferencesAppValueIsForced(key, domain) else { throw DockFailure.preferences }
        let current = try snapshot()
        guard try PinnedApp.readDock(current).samePins(as: expecting) else { throw SwitchError.conflict }
        try preserveOriginal(current)
        try ready()
        guard try PinnedApp.readDock(snapshot()).samePins(as: expecting) else { throw SwitchError.conflict }
        CFPreferencesSetValue(key, tiles as CFArray, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        try synchronize()
        try waitForPins(target.apps, stage: "при записи настроек")
        try refresh()
        refreshed = true
    }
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
        let deadline = ContinuousClock.now + .seconds(8)
        repeat {
            if let app = runningDock(), app.processIdentifier != previousPID {
                previousPID = nil
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while ContinuousClock.now < deadline
        throw DockFailure.notReady
    }
}
