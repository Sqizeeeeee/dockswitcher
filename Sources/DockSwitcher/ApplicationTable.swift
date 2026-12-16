import SwiftUI
import Profiles

// Reuse the visible rows instead of retaining a view and two bindings per application.
struct ApplicationTable: NSViewRepresentable {
    let rows: [PinnedApp]
    let library: Library
    let icons: EditorIcons
    @Binding var profiles: Profiles

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let table = NSTableView()
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.intercellSpacing = .zero
        table.rowHeight = 43
        table.selectionHighlightStyle = .none
        table.gridStyleMask = .solidHorizontalGridLineMask
        let column = NSTableColumn(identifier: .init("application"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        let changed = coordinator.model.rows != rows
        let needsRefresh = coordinator.rendered != profiles ||
            coordinator.model.library.apps != library.apps
        coordinator.rendered = profiles
        coordinator.model = self
        if changed {
            table.reloadData()
            if !rows.isEmpty { table.scrollRowToVisible(0) }
        } else if needsRefresh {
            table.enumerateAvailableRowViews { row, index in
                if let cell = row.view(atColumn: 0) as? AppRow, rows.indices.contains(index) {
                    coordinator.configure(cell, app: rows[index])
                }
            }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var model: ApplicationTable
        var rendered: Profiles

        init(_ model: ApplicationTable) {
            self.model = model
            self.rendered = model.profiles
        }

        func numberOfRows(in tableView: NSTableView) -> Int { model.rows.count }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard model.rows.indices.contains(row) else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("AppRow")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? AppRow ?? AppRow()
            cell.identifier = identifier
            configure(cell, app: model.rows[row])
            return cell
        }

        fileprivate func configure(_ cell: AppRow, app: PinnedApp) {
            let installed = model.library.apps[app.id]
            cell.icon.image = installed.map { model.icons.image(at: $0.url) }
                ?? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Недоступно")
            cell.title.stringValue = installed == nil ? app.name + " · Недоступно" : app.name
            cell.title.textColor = installed == nil ? .systemOrange : .labelColor
            cell.toolTip = app.url.path
            for (id, button) in [(ProfileID.personal, cell.personal), (.work, cell.work)] {
                let profile = rendered[id]
                let checked = profile.contains(app)
                button.state = checked ? .on : .off
                button.isEnabled = checked ? profile.apps.count > 1 : installed != nil
                button.setAccessibilityLabel(app.name + " · " + profile.name)
            }
            cell.app = app
            cell.owner = self
        }

        func setPinned(_ app: PinnedApp, in id: ProfileID, value: Bool) {
            model.profiles[id].setPinned(app, value)
        }
    }
}

private final class AppRow: NSTableCellView {
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    let personal = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let work = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    weak var owner: ApplicationTable.Coordinator?
    var app: PinnedApp?

    init() {
        super.init(frame: .zero)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        icon.imageScaling = .scaleProportionallyUpOrDown
        for view in [icon, title, personal, work] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        for button in [personal, work] {
            button.target = self
            button.action = #selector(toggle(_:))
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            icon.widthAnchor.constraint(equalToConstant: 32),
            icon.heightAnchor.constraint(equalToConstant: 32),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            title.trailingAnchor.constraint(lessThanOrEqualTo: personal.leadingAnchor, constant: -12),
            work.centerXAnchor.constraint(equalTo: trailingAnchor, constant: -70),
            personal.centerXAnchor.constraint(equalTo: work.centerXAnchor, constant: -120)
        ])
    }

    required init?(coder: NSCoder) { nil }

    @objc private func toggle(_ sender: NSButton) {
        guard let app else { return }
        owner?.setPinned(app, in: sender === personal ? .personal : .work, value: sender.state == .on)
    }
}
