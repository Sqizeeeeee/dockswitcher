import Foundation

extension Profile {
    public func contains(_ app: PinnedApp) -> Bool {
        apps.contains { $0.id == app.id }
    }

    public mutating func setPinned(_ app: PinnedApp, _ pinned: Bool) {
        if pinned {
            if !contains(app) { apps.append(app) }
        } else if apps.count > 1 {
            apps.removeAll { $0.id == app.id }
        }
    }

    // The destination is a gap in the original sequence, before removing the source.
    public mutating func insert(_ items: [PinnedApp], at gap: Int) {
        guard (0...apps.count).contains(gap) else { return }
        var seen = Set<String>()
        let unique = items.filter { seen.insert($0.id).inserted }
        let offset = apps[..<gap].filter { !seen.contains($0.id) }.count
        apps.removeAll { seen.contains($0.id) }
        apps.insert(contentsOf: unique, at: offset)
    }
}
