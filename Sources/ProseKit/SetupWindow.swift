#if canImport(AppKit)
import AppKit
import ServiceManagement
import SwiftUI

public enum LoginItem {
    public static var isOn: Bool { SMAppService.mainApp.status == .enabled }
    public static func set(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else if isOn { try SMAppService.mainApp.unregister() }
    }
}

/// State of the setup window. Each step ticks itself off.
@MainActor
public final class SetupModel: ObservableObject {
    public enum AI: Equatable { case checking, ready, problem(String) }

    @Published public var ai = AI.checking
    @Published public var aiName = ""
    @Published public var accessibility = false
    @Published public var loginItem = false
    @Published public var loginProblem: String?
    @Published public var hotkey = ""
    /// The person pressed Allow and the grant did not arrive: offer a clean start.
    @Published public var showReset = false

    public init() {}
    public var isDone: Bool { ai == .ready && accessibility }
}

struct SetupView: View {
    @ObservedObject var model: SetupModel
    var allow: () -> Void = {}
    var reset: () -> Void = {}
    var chooseAI: () -> Void = {}
    var retryAI: () -> Void = {}
    var setLogin: (Bool) -> Void = { _ in }
    var importSettings: () -> Void = {}
    var done: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Set up Prose").font(.title2.weight(.semibold))

            step(done: model.ai == .ready, busy: model.ai == .checking, title: "AI: \(model.aiName)", note: aiNote) {
                if case .problem = model.ai {
                    Button("Try Again", action: retryAI)
                    Button("Choose…", action: chooseAI)
                } else {
                    Button("Change…", action: chooseAI)
                }
            }
            step(done: model.accessibility, title: "Accessibility",
                 note: model.accessibility ? "Prose can paste for you."
                    : model.showReset ? "Switch Prose on in the list. Already on? Then press Reset and switch it on again."
                    : "Lets Prose paste into your apps. It reads a window only when you ask.") {
                if !model.accessibility {
                    if model.showReset { Button("Reset", action: reset) }
                    Button("Allow…", action: allow).buttonStyle(.borderedProminent)
                }
            }
            step(done: model.loginItem, title: "Open at login", note: model.loginProblem ?? "Keeps \(model.hotkey) working after a restart.") {
                Toggle("Open at login", isOn: Binding(get: { model.loginItem }, set: setLogin))
                    .labelsHidden().toggleStyle(.switch)
            }

            Divider()
            HStack {
                Button("Import settings from another Mac…", action: importSettings).buttonStyle(.link)
                Spacer()
                if model.isDone { Text("Press \(model.hotkey) in any app").foregroundStyle(.secondary) }
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 540)
    }

    private var aiNote: String {
        switch model.ai {
        case .checking: return "Sending a short test…"
        case .ready: return "It works."
        case .problem(let text): return text
        }
    }

    private func step<Trailing: View>(
        done: Bool, busy: Bool = false, title: String, note: String, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Group {
                if busy { ProgressView().controlSize(.small) } else {
                    Image(systemName: done ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20))
                        .foregroundStyle(done ? Color.green : Color.secondary)
                        .accessibilityLabel(done ? "Done" : "Not done")
                }
            }
            .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(.init(note)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            trailing()
        }
    }
}

public enum SetupSnapshot {
    /// Render offscreen for `prose snapshot --setup`.
    @MainActor
    public static func render(done: Bool) -> NSImage? {
        let model = SetupModel()
        model.aiName = LLMProvider.claudeSubscription.displayName
        model.hotkey = ComposerConfig.defaultHotkey.label
        model.ai = done ? .ready : .problem("The `claude` CLI is not installed on this Mac. Install it and sign in, or choose another AI.")
        model.accessibility = done
        model.loginItem = done
        let view = NSHostingView(rootView: SetupView(model: model).background(Color(nsColor: .windowBackgroundColor)))
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(rep)
        return image
    }
}
#endif
