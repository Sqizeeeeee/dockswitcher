import SwiftUI
import Profiles
import UniformTypeIdentifiers

// Command Line Tools ships the property wrapper but lacks the SwiftUI State macro.
typealias ViewState<Value> = SwiftUI.State<Value>

@main
enum DockSwitcherApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let controller = Controller()
        app.setActivationPolicy(.accessory)
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}

private let directory = URL.applicationSupportDirectory.appending(path: "DockSwitcher")
private let originalPins = directory.appendingPathComponent("original-pins.plist")

enum Operation: Sendable {
    case toggle, restore, recover
}

@MainActor
final class Controller: NSObject, ObservableObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    @Published var store: ProfileStore?
    @Published var draft: Profiles?
    @Published var error: String?
    @Published var work = false
    @Published var busy = false
    @Published var status = ""
    @Published var hasBackup = false

    @Published private(set) var shortcut = Shortcut.off
    @Published var showsHUD = UserDefaults.standard.object(forKey: "showsHUD") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showsHUD, forKey: "showsHUD")
            if !showsHUD { hud.dismiss() }
        }
    }
    let hud = ProfileHUD()
    private let hotKey = HotKey()
    private var item: NSStatusItem?
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        load()
        refreshIcon()
        hotKey.action = { [weak self] in self?.toggle() }
        let preferred = UserDefaults.standard.string(forKey: "shortcut").flatMap(Shortcut.init(rawValue:))
        chooseShortcut(preferred ?? .standard)
        let firstLaunch = !UserDefaults.standard.bool(forKey: "hasOpenedSettings") &&
            !FileManager.default.fileExists(atPath: directory.appendingPathComponent("profiles.json").path)
        if error != nil || store?.profiles.needsRecovery == true || firstLaunch {
            showSettings()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    func chooseShortcut(_ value: Shortcut) {
        guard value != shortcut else { return }
        guard hotKey.register(value) else {
            error = "Не удалось зарегистрировать \(value.rawValue). Возможно, сочетание занято. Выберите другое."
            return
        }
        shortcut = value
        if UserDefaults.standard.string(forKey: "shortcut") != value.rawValue {
            UserDefaults.standard.set(value.rawValue, forKey: "shortcut")
        }
    }

    func applicationWillTerminate(_ notification: Notification) { hotKey.stop() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if busy { return .terminateCancel }
        if let store, draft != store.profiles {
            showSettings()
            status = "Сохраните или отмените правки перед выходом"
            return .terminateCancel
        }
        return .terminateNow
    }

    private func refreshIcon() {
        let profiles = store?.profiles
        let active = profiles.map { $0[$0.active] }
        let symbol = busy ? "hourglass" : (profiles?.needsRecovery == false ? active?.symbol : nil)
        let image = NSImage(systemSymbolName: symbol ?? "exclamationmark.triangle",
                            accessibilityDescription: "DockSwitcher")
        item?.button?.image = image
        item?.button?.title = image == nil ? "DS" : ""
        item?.button?.toolTip = active?.name ?? "DockSwitcher"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, enabled: Bool = true) -> NSMenuItem {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.isEnabled = enabled
            return entry
        }
        if let profiles = store?.profiles {
            let enabled = !busy && !profiles.needsRecovery && draft == profiles
            for id in [ProfileID.personal, .work] {
                let entry = add(profiles[id].name, #selector(selectProfile(_:)), enabled: enabled)
                entry.tag = id == .personal ? 0 : 1
                entry.state = profiles.active == id ? .on : .off
            }
            menu.addItem(.separator())
            let suffix = shortcut == .off ? "" : "     " + shortcut.rawValue
            _ = add("Переключить" + suffix, #selector(toggle), enabled: enabled)
            menu.addItem(.separator())
        }
        _ = add("Настройки…", #selector(showSettings)).keyEquivalent = ","
        _ = add("Выйти", #selector(quit), enabled: !busy).keyEquivalent = "q"
    }

    @objc private func selectProfile(_ sender: NSMenuItem) {
        let requested: ProfileID = sender.tag == 0 ? .personal : .work
        if store?.profiles.active != requested { toggle() }
    }

    @objc private func toggle() {
        guard store?.profiles.needsRecovery == false else { showSettings(); return }
        perform(.toggle)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func showSettings() {
        if !UserDefaults.standard.bool(forKey: "hasOpenedSettings") {
            UserDefaults.standard.set(true, forKey: "hasOpenedSettings")
        }
        if window == nil {
            let panel = NSWindow(contentViewController: NSHostingController(rootView: Editor(model: self)))
            panel.title = "DockSwitcher"
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.setContentSize(NSSize(width: 910, height: 680))
            panel.center()
            window = panel
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window = nil
        // Wait for AppKit to finish its close animation and release backing stores.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if self.window == nil { _ = malloc_zone_pressure_relief(nil, 0) }
        }
    }

    func save() {
        guard let draft, !busy else { return }
        do {
            try store?.save(draft)
            refreshIcon()
            status = "Профили сохранены"
        } catch { self.error = error.localizedDescription }
    }

    private func update(_ loaded: ProfileStore) {
        store = loaded
        draft = loaded.profiles
        work = loaded.profiles.active == .work
        hasBackup = FileManager.default.fileExists(atPath: originalPins.path)
        refreshIcon()
    }

    func load() {
        do {
            let dock = SystemDock(backup: originalPins)
            update(try ProfileStore(file: directory.appendingPathComponent("profiles.json"),
                                    currentDock: dock.snapshot))
        } catch { self.error = error.localizedDescription }
    }

    func perform(_ operation: Operation) {
        guard !busy, let current = store else { return }
        guard draft == current.profiles else {
            showSettings()
            status = "Сначала сохраните или отмените правки"
            return
        }
        busy = true
        refreshIcon()
        status = ""
        Task {
            let (result, problem) = await Task.detached { () -> (ProfileStore, String?) in
                var copy = current
                let dock = SystemDock(backup: originalPins)
                do {
                    switch operation {
                    case .toggle: try copy.toggle(using: dock)
                    case .recover: try copy.recover(using: dock)
                    case .restore: try copy.restoreOriginal(Data(contentsOf: originalPins), using: dock)
                    }
                    return (copy, nil)
                } catch { return (copy, error.localizedDescription) }
            }.value
            update(result)
            busy = false
            refreshIcon()
            if problem != nil { showSettings() }
            error = problem
            if problem == nil {
                if operation == .toggle && showsHUD {
                    hud.show(result.profiles[result.profiles.active])
                }
                status = switch operation {
                case .toggle: "Профиль переключён"
                case .recover: "Предыдущая раскладка восстановлена"
                case .restore: "Исходная раскладка восстановлена. Сохранённые профили не изменены."
                }
            }
        }
    }
}

struct Editor: View {
    @ObservedObject var model: Controller

    var body: some View {
        VStack(spacing: 16) {
            if model.busy {
                ProgressView("Проверяем Dock…")
            } else if model.store?.profiles.needsRecovery == true {
                ContentUnavailableView("Переключение прервано", systemImage: "arrow.uturn.backward",
                    description: Text("Правки заблокированы до проверки предыдущей раскладки."))
                Button("Проверить и восстановить") { model.perform(.recover) }
            } else if let binding = Binding($model.draft), let saved = model.store?.profiles {
                ProfileEditor(model: model, profiles: binding, saved: saved)
                Divider()
                HStack {
                    Text(!model.status.isEmpty ? model.status : model.draft != saved ? "Сохраните правки перед переключением." :
                         "Активный профиль — " + saved[saved.active].name)
                        .foregroundStyle(.secondary).font(.callout)
                    Spacer()
                    Button("Отменить") { model.draft = model.store?.profiles }
                        .disabled(model.draft == model.store?.profiles)
                    Button("Сохранить") {
                        model.save()
                    }.keyboardShortcut(.defaultAction)
                    .disabled(model.draft == saved)
                }
            } else {
                ContentUnavailableView("Профили не загружены", systemImage: "dock.rectangle")
                Button("Повторить", action: model.load)
            }
        }
        .onChange(of: model.draft) { _, _ in if model.draft != model.store?.profiles { model.status = "" } }
        .padding(20).frame(minWidth: 720, minHeight: 550)
        .alert("DockSwitcher", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("Закрыть") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

}
