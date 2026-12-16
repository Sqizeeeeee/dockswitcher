import SwiftUI
import Profiles
import UniformTypeIdentifiers

private enum Filter: String, CaseIterable {
    case all = "Все", pinned = "В Dock", shared = "В обоих профилях", missing = "Недоступные"
}

@MainActor
final class EditorIcons {
    private let images = NSCache<NSURL, NSImage>()

    init() { images.countLimit = 48 }

    func image(at url: URL) -> NSImage {
        if let image = images.object(forKey: url as NSURL) { return image }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        images.setObject(image, forKey: url as NSURL)
        return image
    }

    func reset() { images.removeAllObjects() }
}

struct ProfileEditor: View {
    @ViewState private var icons = EditorIcons()
    @ObservedObject var model: Controller
    @Binding var profiles: Profiles
    let saved: Profiles
    @ViewState private var library = Library()
    @ViewState private var query = ""
    @ViewState private var filter = Filter.all
    @ViewState private var scanning = true
    @ViewState private var revision = 0
    @ViewState private var settings = false
    @ViewState private var renaming = false
    @ViewState private var warning: String?
    @ViewState private var insertion: Int?

    private var selected: ProfileID { model.work ? .work : .personal }
    private var profile: Profile { profiles[selected] }
    private var pinned: [PinnedApp] { profiles.personal.apps + profiles.work.apps }

    var body: some View {
        HStack {
            Picker("Профиль", selection: Binding(get: { settings ? 2 : model.work ? 1 : 0 }, set: {
                settings = $0 == 2
                if !settings { model.work = $0 == 1 }
            })) {
                Label(profiles.personal.name, systemImage: profiles.personal.symbol).tag(0)
                Label(profiles.work.name, systemImage: profiles.work.symbol).tag(1)
                Label("Основные", systemImage: "gearshape").tag(2)
            }
            .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 480)
            Spacer()
            Button("Переключить Dock") { model.perform(.toggle) }
                .disabled(profiles != saved)
                .help("При смене значков Dock кратковременно перезапустится")
        }
        // The toolbar persists across tabs, so changing tabs never restarts the scan.
        .task(id: revision) {
            scanning = true
            let result = await Library.scan(pinned: pinned)
            guard !Task.isCancelled else { return }
            icons.reset()
            library = result
            scanning = false
        }
        if settings {
            Form {
                LoginItem()
                Section("Переключение") {
                    Picker("Глобальное сочетание", selection: Binding(
                        get: { model.shortcut }, set: { model.chooseShortcut($0) }
                    )) {
                        ForEach(Shortcut.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Text("При смене значков Dock кратковременно перезапустится.")
                        .foregroundStyle(.secondary)
                }
                Section("Уведомление") {
                    Toggle("Показывать профиль после переключения", isOn: $model.showsHUD)
                        .toggleStyle(.switch)
                    Button("Предпросмотр уведомления") { model.hud.show(saved[saved.active]) }
                        .disabled(!model.showsHUD)
                }
                if model.hasBackup {
                    Section("Восстановление") {
                        Button("Вернуть исходный Dock") { model.perform(.restore) }
                            .disabled(profiles != saved)
                    }
                }
            }.formStyle(.grouped)
        } else if scanning && library.apps.isEmpty {
            Text("Загружаем приложения…")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                HStack {
                    Text("Предпросмотр Dock").font(.headline)
                    Text("\(profile.apps.count)").foregroundStyle(.secondary).monospacedDigit()
                    Button("Изменить профиль", systemImage: "pencil") { renaming = true }
                        .buttonStyle(.borderless).labelStyle(.iconOnly)
                        .popover(isPresented: $renaming) { renamePanel }
                    Spacer()
                    Text("Перетащите значки, чтобы изменить порядок").font(.callout).foregroundStyle(.secondary)
                }
                preview
                toolbar
                if let warning { Text(warning).foregroundStyle(.orange).font(.callout) }
                results
            }
            .dropDestination(for: URL.self) { urls, _ in add(urls) }
        }
    }

    private var renamePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Название и значок").font(.headline)
            TextField("Название профиля", text: model.work ? $profiles.work.name : $profiles.personal.name)
            Picker("Значок", selection: model.work ? $profiles.work.symbol : $profiles.personal.symbol) {
                ForEach(["house", "briefcase", "laptopcomputer", "star", "moon"], id: \.self) {
                    Image(systemName: $0).tag($0)
                }
            }.labelsHidden().pickerStyle(.segmented)
        }.padding().frame(width: 270)
    }

    private var toolbar: some View {
        HStack {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Поиск приложений", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button("Очистить", systemImage: "xmark.circle.fill") { query = "" }
                        .buttonStyle(.plain).labelStyle(.iconOnly)
                }
            }
            .padding(8).background(.quaternary.opacity(0.5), in: Capsule())
            Picker("Показать", selection: $filter) {
                ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().fixedSize()
            Button("Из Finder…", systemImage: "plus", action: choose)
            Button("Обновить список", systemImage: "arrow.clockwise") { revision += 1 }
                .labelStyle(.iconOnly).disabled(scanning)
        }
    }

    private func icon(_ app: PinnedApp, size: CGFloat) -> some View {
        Group {
            if let installed = library.apps[app.id] {
                Image(nsImage: icons.image(at: installed.url)).resizable()
            } else {
                Image(systemName: "exclamationmark.triangle")
                    .resizable().scaledToFit().padding(4).foregroundStyle(.secondary)
            }
        }.frame(width: size, height: size)
    }

    private var preview: some View {
        GeometryReader { geo in
            let size = max(31, min(54, (geo.size.width - 22) / CGFloat(profile.apps.count) - 3))
            let stride = size + 3
            let inset = max(10, (geo.size.width - stride * CGFloat(profile.apps.count)) / 2)
            let gap: (CGFloat) -> Int = { x in
                min(profile.apps.count, max(0, Int(((x - inset) / stride).rounded())))
            }
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(profile.apps) { app in
                        icon(app, size: size)
                            .padding(.horizontal, 1.5).frame(height: 60)
                            .contentShape(Rectangle())
                            .help(app.name).accessibilityLabel(app.name)
                            .draggable(app.url)
                            .contextMenu {
                                Button("Убрать из профиля") { profiles[selected].setPinned(app, false) }
                                    .disabled(profile.apps.count == 1)
                                Button("В начало") { profiles[selected].insert([app], at: 0) }
                                Button("В конец") { profiles[selected].insert([app], at: profile.apps.count) }
                            }
                    }
                }
                .padding(.horizontal, inset)
                .contentShape(Rectangle())
                .overlay(alignment: .leading) {
                    if let insertion {
                        Capsule().fill(Color.accentColor).frame(width: 2, height: 34)
                            .offset(x: inset + CGFloat(insertion) * stride - 1)
                            .allowsHitTesting(false)
                    }
                }
                .dropDestination(for: URL.self) { urls, session in
                    insertion = nil
                    _ = add(urls, at: gap(session.location.x))
                }
                .onDropSessionUpdated { session in
                    switch session.phase {
                    case .entering, .active:
                        let destination = gap(session.location.x)
                        if insertion != destination { insertion = destination }
                    default: insertion = nil
                    }
                }
            }.frame(height: 64)
        }
        .frame(height: 64)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.quaternary))
    }

    private var matches: [PinnedApp] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidates = filter == .pinned ? profile.apps : library.sorted
        if filter != .pinned {
            var missing = Set<String>()
            for app in pinned where library.apps[app.id] == nil && missing.insert(app.id).inserted {
                candidates.append(app)
            }
        }
        if text.isEmpty && (filter == .all || filter == .pinned) { return candidates }
        return candidates.filter { app in
            if filter == .shared && !(profiles.personal.contains(app) && profiles.work.contains(app)) { return false }
            if filter == .missing && library.apps[app.id] != nil { return false }
            return text.isEmpty || app.name.localizedStandardContains(text)
                || app.url.lastPathComponent.localizedStandardContains(text)
                || app.id.localizedStandardContains(text)
        }
    }

    private var results: some View {
        let rows = matches
        return VStack(spacing: 0) {
            HStack {
                Text("Приложения · \(rows.count)")
                Spacer()
                ForEach([ProfileID.personal, .work], id: \.self) { id in
                    Text(profiles[id].name).lineLimit(1).frame(width: 112)
                        .foregroundStyle(id == selected ? Color.accentColor : Color.secondary)
                }
            }
            .font(.subheadline.weight(.medium)).padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            ApplicationTable(rows: rows, library: library, icons: icons, profiles: $profiles)
            .overlay {
                if scanning { ProgressView() }
                else if rows.isEmpty { ContentUnavailableView("Нет приложений", systemImage: "magnifyingglass") }
            }
        }
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
    }

    private func choose() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.allowsMultipleSelection = true
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        if picker.runModal() == .OK { _ = add(picker.urls) }
    }

    @discardableResult private func add(_ urls: [URL], at index: Int? = nil) -> Bool {
        let apps = urls.compactMap { url -> PinnedApp? in
            if let existing = profile.apps.first(where: { $0.url.path == url.path }) { return existing }
            guard let app = Library.application(at: url) else { return nil }
            library.add(app)
            return app
        }
        warning = apps.count == urls.count ? nil : "Добавить можно только приложения .app"
        if let index { profiles[selected].insert(apps, at: index) }
        else { for app in apps { profiles[selected].setPinned(app, true) } }
        return !apps.isEmpty
    }
}
