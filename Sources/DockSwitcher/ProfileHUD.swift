import AppKit
import Profiles

@MainActor
final class ProfileHUD {
    private var panel: NSPanel?
    private var dismissal: Task<Void, Never>?

    func dismiss() {
        dismissal?.cancel()
        dismissal = nil
        panel?.orderOut(nil)
        panel = nil
    }

    func show(_ profile: Profile) {
        dismiss()
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        else { return }

        let label = NSTextField(labelWithString: profile.name)
        label.font = .systemFont(ofSize: 16, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.alignment = .center
        let width = min(320, max(144, ceil(label.intrinsicContentSize.width) + 52))
        let area = screen.visibleFrame
        let rect = NSRect(x: (area.midX - width / 2).rounded(), y: (area.midY - 54).rounded(),
                          width: width, height: 108)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle, .transient]
        panel.animationBehavior = .none

        let material = NSVisualEffectView(frame: NSRect(origin: .zero, size: rect.size))
        material.material = .hudWindow
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 24
        material.layer?.cornerCurve = .continuous
        material.layer?.masksToBounds = true
        let icon = NSImageView(frame: NSRect(x: width / 2 - 24, y: 46, width: 48, height: 44))
        icon.image = NSImage(systemSymbolName: profile.symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "dock.rectangle", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 33, weight: .medium)
        icon.contentTintColor = .labelColor
        label.frame = NSRect(x: 18, y: 17, width: width - 36, height: 23)
        material.addSubview(icon)
        material.addSubview(label)
        panel.contentView = material
        self.panel = panel
        panel.orderFrontRegardless()
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1150)) } catch { return }
            self?.dismiss()
        }
    }
}
