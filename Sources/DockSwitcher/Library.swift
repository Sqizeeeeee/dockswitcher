import AppKit
import Profiles

struct Library {
    private(set) var apps: [String: PinnedApp] = [:]
    private(set) var sorted: [PinnedApp] = []

    mutating func add(_ app: PinnedApp) {
        guard apps[app.id] != app else { return }
        apps[app.id] = app
        sortApps()
    }

    private mutating func sortApps() {
        sorted = apps.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func application(at url: URL) -> PinnedApp? {
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              let info = CFBundleCopyInfoDictionaryForURL(url as CFURL) as? [String: Any],
              let id = info["CFBundleIdentifier"] as? String, !id.isEmpty,
              let executable = info["CFBundleExecutable"] as? String, !executable.isEmpty else { return nil }
        let name = FileManager.default.displayName(atPath: url.path)
        return PinnedApp(id: id, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name, url: url)
    }

    @concurrent static func scan(pinned: [PinnedApp]) async -> Library {
        collect(pinned: pinned)
    }

    private static func collect(pinned: [PinnedApp]) -> Library {
        var result = Library()
        let fm = FileManager.default
        let directories = [URL(fileURLWithPath: "/Applications"),
                           URL(fileURLWithPath: "/System/Applications"),
                           fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        for dir in directories {
            guard let files = fm.enumerator(at: dir, includingPropertiesForKeys: [.isPackageKey],
                                           options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in files {
                if Task.isCancelled { return result }
                guard url.pathExtension.lowercased() == "app",
                      let app = autoreleasepool(invoking: { application(at: url) }),
                      result.apps[app.id] == nil else { continue }
                result.apps[app.id] = app
            }
        }
        // Include pinned bundles outside the standard directories, including nested apps.
        var visited = Set<URL>()
        for app in pinned where visited.insert(app.url).inserted {
            if result.apps[app.id]?.url.path == app.url.path { continue }
            if Task.isCancelled { break }
            if let local = application(at: app.url), local.id == app.id {
                result.apps[app.id] = local
            } else if result.apps[app.id] == nil,
                      let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.id),
                      let local = application(at: url), local.id == app.id {
                result.apps[app.id] = local
            }
        }
        result.sortApps()
        return result
    }
}
