#if canImport(AppKit)
import AppKit
import SwiftUI

/// What the coach panel shows.
@MainActor
public final class CoachViewModel: ObservableObject {
    @Published public var appName: String = ""
    @Published public var intent: String?
    @Published public var missing: String?
    @Published public var suggestion: String = ""
    /// True when Apply replaces the field. False when it copies (terminals,
    /// long documents): the panel then says "Copy" instead of "Apply".
    @Published public var canReplace: Bool = true
    @Published public var applyLabel: String = "⌥⌘↩"
    @Published public var status: String?

    public init() {}
}

struct CoachPanelView: View {
    @ObservedObject var model: CoachViewModel
    let onApply: () -> Void
    let onCopy: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles").foregroundStyle(.tint)
                Text("Prose coach · \(model.appName)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Dismiss (or keep typing)")
            }

            if model.intent != nil || model.missing != nil {
                VStack(alignment: .leading, spacing: 3) {
                    if let intent = model.intent { note("Goal", intent) }
                    if let missing = model.missing { note("Added", missing) }
                }
            }

            ScrollView {
                Text(model.suggestion)
                    .font(.system(size: 12.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(maxHeight: 220)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))

            HStack(spacing: 8) {
                if let status = model.status {
                    Text(status).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                if model.canReplace {
                    Button(action: onCopy) { Text("Copy") }
                }
                Button(action: onApply) {
                    HStack(spacing: 6) {
                        Text(model.canReplace ? "Apply" : "Copy")
                        Text(model.applyLabel).font(.system(size: 11, weight: .semibold)).opacity(0.55)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .frame(width: 440)
    }

    private func note(_ label: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .leading)
            Text(text).font(.system(size: 11)).foregroundStyle(.primary.opacity(0.85))
        }
    }
}

/// A floating panel that never takes focus: the source app keeps keyboard
/// focus, so typing continues and the apply hotkey pastes into the right field.
final class NonKeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class CoachPanelPresenter {
    public let model = CoachViewModel()
    private var panel: NSPanel?
    public var onApply: (() -> Void)?
    public var onCopy: (() -> Void)?
    public var onDismiss: (() -> Void)?

    public init() {}

    public var isVisible: Bool { panel?.isVisible ?? false }

    public func show(near anchor: NSRect?) {
        model.status = nil
        let panel = existingOrNewPanel()
        panel.contentView?.layoutSubtreeIfNeeded()
        let fitting = panel.contentView?.fittingSize ?? NSSize(width: 440, height: 200)
        panel.setContentSize(fitting)
        position(panel, near: anchor)
        panel.orderFrontRegardless()
    }

    public func hide() {
        panel?.orderOut(nil)
    }

    private func existingOrNewPanel() -> NSPanel {
        if let panel { return panel }
        let view = CoachPanelView(
            model: model,
            onApply: { [weak self] in self?.onApply?() },
            onCopy: { [weak self] in self?.onCopy?() },
            onDismiss: { [weak self] in self?.onDismiss?() }
        )
        let hosting = NSHostingView(rootView: view)
        let panel = NonKeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 200),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        hosting.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        panel.contentView = effect
        self.panel = panel
        return panel
    }

    /// Below the caret when there is room, else above it; clamped on-screen.
    private func position(_ panel: NSPanel, near anchor: NSRect?) {
        let size = panel.frame.size
        let point = anchor.map { NSPoint(x: $0.minX, y: $0.minY) } ?? NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        var x = point.x
        var y = point.y - size.height - 8
        if y < visible.minY + 8, let anchor {
            y = anchor.maxY + 8
        }
        x = min(max(visible.minX + 8, x), visible.maxX - size.width - 8)
        y = min(max(visible.minY + 8, y), visible.maxY - size.height - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// Render offscreen for `prose snapshot --coach`.
    public func renderForSnapshot() -> NSImage? {
        let panel = existingOrNewPanel()
        guard let content = panel.contentView else { return nil }
        content.layoutSubtreeIfNeeded()
        panel.setContentSize(content.fittingSize)
        content.layoutSubtreeIfNeeded()
        let bounds = content.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = content.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        content.cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        return image
    }
}
#endif
