import ServiceManagement
import SwiftUI

struct LoginItem: View {
    @ViewState private var status = SMAppService.Status.notRegistered
    @ViewState private var failure: String?
    @ViewState private var changing = false

    private var bundled: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    var body: some View {
        Section("Запуск") {
            Toggle("Запускать при входе в macOS", isOn: Binding(
                get: { status == .enabled || status == .requiresApproval },
                set: change
            )).toggleStyle(.switch).disabled(!bundled || changing)
            if !bundled {
                Text("Для автозапуска откройте DockSwitcher.app из Finder.")
            } else if status == .requiresApproval {
                Text("Для автозапуска разрешите DockSwitcher в настройках macOS.")
                Button("Открыть объекты входа") { SMAppService.openSystemSettingsLoginItems() }
            }
            if let failure { Text(failure).foregroundStyle(.red) }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func refresh() {
        if bundled { status = SMAppService.mainApp.status }
    }

    private func change(_ enabled: Bool) {
        guard !changing else { return }
        failure = nil
        changing = true
        Task {
            defer { refresh(); changing = false }
            do { try await Self.updateRegistration(enabled) }
            catch { failure = "Не удалось изменить автозапуск. \(error.localizedDescription)" }
        }
    }

    @concurrent private static func updateRegistration(_ enabled: Bool) async throws {
        if enabled { try SMAppService.mainApp.register() }
        else { try await SMAppService.mainApp.unregister() }
    }
}
