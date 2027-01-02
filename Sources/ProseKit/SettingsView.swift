#if canImport(AppKit)
import AppKit
import Combine
import SwiftUI

/// Settings as the window edits them. Every change applies at once.
@MainActor
public final class SettingsModel: ObservableObject {
    @Published public var config: ProseConfig
    @Published public var loginItem = false
    /// Shared with the setup window: whether the chosen AI answers.
    @Published public var ai = SetupModel.AI.checking
    @Published var hasKey = false

    /// Last model choices per provider, so switching back and forth loses nothing.
    private var models: [LLMProvider: (rewrite: String, popup: String?)] = [:]
    private var saving: AnyCancellable?
    private var applied: ProseConfig

    public var onChange: (ProseConfig) -> Void = { _ in }
    public var onKey: () -> Void = {}
    public var onLogin: (Bool) -> Void = { _ in }
    public var onRetry: () -> Void = {}

    public init(config: ProseConfig) {
        self.config = config
        applied = config
        refreshKey()
        // Typing saves at a pause, not at each letter.
        saving = $config.dropFirst().debounce(for: .milliseconds(400), scheduler: RunLoop.main).sink { [weak self] in self?.apply($0) }
    }

    /// Takes settings that changed elsewhere, such as the menu or an import.
    public func adopt(_ new: ProseConfig) {
        applied = new
        if config != new { config = new }
        refreshKey()
    }

    /// Saves now. Called when the window closes, so the last edit is never lost.
    public func flush() { apply(config) }

    private func apply(_ new: ProseConfig) {
        guard new != applied else { return }
        applied = new
        onChange(new)
    }

    var provider: LLMProvider {
        get { config.provider }
        set {
            guard newValue != config.provider else { return }
            models[config.provider] = (config.model, config.composer.model)
            var c = config
            c.provider = newValue
            c.model = models[newValue]?.rewrite ?? newValue.defaultModel
            c.composer.model = models[newValue]?.popup
            config = c
            refreshKey()
        }
    }

    func saveKey(_ key: String) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let service = config.provider.keychainService else { return }
        flush()
        Keychain.write(key, service: service)
        refreshKey()
        onKey()
    }

    private func refreshKey() { hasKey = config.provider.keychainService.map { Keychain.read(service: $0) != nil } ?? false }
}

// MARK: General

struct GeneralSettings: View {
    @ObservedObject var model: SettingsModel
    @State private var key = ""

    var body: some View {
        Form {
            Section("AI") {
                Picker("Use", selection: Binding(get: { model.provider }, set: { model.provider = $0; key = "" })) {
                    ForEach(LLMProvider.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                if model.provider == .ollama {
                    TextField("Server", text: $model.config.ollamaBaseURL, prompt: Text("http://localhost:11434"))
                }
                if model.provider.needsKey {
                    LabeledContent("API key") {
                        HStack {
                            SecureField("API key", text: $key, prompt: Text(model.hasKey ? "Saved in your Keychain" : "Paste your key"))
                                .labelsHidden().onSubmit(saveKey)
                            Button("Save", action: saveKey).disabled(key.isEmpty)
                        }
                    }
                }
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        switch model.ai {
                        case .checking: ProgressView().controlSize(.small); Text("Checking…")
                        case .ready: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green); Text("Works")
                        case .problem(let text):
                            Text(.init(text)).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                            Button("Try Again") { model.onRetry() }
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            }
            Section {
                ModelPicker(title: "Prompt popup", provider: model.provider, automatic: automaticPopupModel, model: $model.config.composer.model)
                ModelPicker(title: "Rewrite selection", provider: model.provider, automatic: nil,
                            model: Binding(get: { model.config.model }, set: { model.config.model = $0 ?? model.provider.defaultModel }))
                if model.provider == .ollama {
                    // The other providers take no temperature.
                    Slider(value: $model.config.temperature, in: 0...1) { Text("Creativity") } minimumValueLabel: { Text("Low") } maximumValueLabel: { Text("High") }
                }
            } header: { Text("Models") } footer: {
                Text("The popup runs at each typing pause, so a fast model feels best there.").settingsNote()
            }
            Section {
                Toggle("Open at login", isOn: Binding(get: { model.loginItem }, set: { model.onLogin($0) }))
            }
        }
        .settingsForm()
    }

    private var automaticPopupModel: String {
        model.provider == .claudeSubscription ? "Automatic (Sonnet)" : "Same as rewrites"
    }

    private func saveKey() {
        model.saveKey(key)
        key = ""
    }
}

/// Presets, plus any other model id.
private struct ModelPicker: View {
    let title: String
    let provider: LLMProvider
    /// Title of the nil choice, or none.
    let automatic: String?
    @Binding var model: String?
    @State private var typing = false

    private var isPreset: Bool { model.map(provider.modelPresets.contains) ?? (automatic != nil) }
    private static let other = "__other__"

    var body: some View {
        Picker(title, selection: Binding(
            get: { typing || !isPreset ? Self.other : model ?? "__auto__" },
            set: { choice in
                typing = choice == Self.other
                if !typing { model = choice == "__auto__" ? nil : choice }
            })) {
            if let automatic { Text(automatic).tag("__auto__") }
            ForEach(provider.modelPresets, id: \.self) { Text(Self.name($0)).tag($0) }
            Divider()
            Text("Other…").tag(Self.other)
        }
        .onChange(of: provider) { typing = false }
        if typing || !isPreset {
            TextField("Model ID", text: Binding(get: { model ?? "" }, set: { model = $0.trimmingCharacters(in: .whitespaces) }))
        }
    }

    static func name(_ id: String) -> String {
        id.isEmpty ? "Chosen by the CLI" : ["sonnet", "opus", "haiku"].contains(id) ? id.capitalized : id
    }
}

// MARK: Shortcuts

struct ShortcutSettings: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                shortcut("New prompt", $model.config.composer.hotkey, standard: ComposerConfig.defaultHotkey)
                Toggle("Score drafts and suggest a better version", isOn: $model.config.composer.suggestions)
            } header: { Text("Prompt popup") } footer: {
                Text("When this is off, nothing you type in the popup goes to the AI.").settingsNote()
            }
            Section {
                shortcut("Rewrite selection", $model.config.hotkey, standard: .default)
                Toggle("Also on force-click", isOn: $model.config.forceClickEnabled)
            } header: { Text("Selected text") } footer: {
                if same { Text("Both shortcuts are the same. Change one of them.").settingsNote().foregroundStyle(.orange) }
            }
            Section {
                Toggle("Live Coach", isOn: $model.config.coach.enabled)
            } footer: {
                Text("Suggests a stronger version while you type in apps such as Slack, Notes, and Ghostty. Each pause sends that text to the AI.").settingsNote()
            }
        }
        .settingsForm()
    }

    private var same: Bool {
        let a = model.config.hotkey, b = model.config.composer.hotkey
        return a.keyCode == b.keyCode && a.modifiers == b.modifiers
    }

    private func shortcut(_ title: String, _ hotkey: Binding<HotkeyConfig>, standard: HotkeyConfig) -> some View {
        LabeledContent(title) {
            HStack {
                if hotkey.wrappedValue != standard {
                    Button("Use \(standard.label)") { hotkey.wrappedValue = standard }.buttonStyle(.link)
                }
                HotkeyRecorder(hotkey: hotkey).frame(width: 170, height: 24)
            }
        }
    }
}

// MARK: Style

struct StyleSettings: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            LineList(title: "Always", note: "Rules that Prose must follow.", add: "Add a rule", standard: ProseConfig.defaultRules, lines: $model.config.rules)
            LineList(title: "When it helps", note: "Preferences that Prose uses when they improve the text. Both lists shape the popup and the rewrites.",
                     add: "Add a preference", standard: ProseConfig.defaultPreferences, lines: $model.config.preferences)
        }
        .settingsForm()
    }
}

/// One editable row per line.
private struct LineList: View {
    struct Row: Identifiable, Equatable { let id = UUID(); var text: String }

    let title: String, note: String, add: String
    let standard: [String]
    @Binding var lines: [String]
    @State private var rows: [Row] = []
    @FocusState private var focus: UUID?

    private static func clean(_ rows: [Row]) -> [String] {
        rows.map { $0.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        Section {
            ForEach($rows) { $row in
                HStack(alignment: .firstTextBaseline) {
                    TextField("Text", text: $row.text, prompt: Text("Write it as you would say it"), axis: .vertical)
                        .labelsHidden().multilineTextAlignment(.leading).focused($focus, equals: row.id)
                    Button { rows.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Remove").accessibilityLabel("Remove: \(row.text)")
                }
            }
            HStack {
                Button { let row = Row(text: ""); rows.append(row); focus = row.id } label: { Label(add, systemImage: "plus") }.buttonStyle(.borderless)
                Spacer()
                if lines != standard { Button("Restore defaults") { lines = standard }.buttonStyle(.link) }
            }
        } header: { Text(title) } footer: { Text(note).settingsNote() }
        .onAppear { rows = lines.map { Row(text: $0) } }
        .onChange(of: rows) { if Self.clean(rows) != lines { lines = Self.clean(rows) } }
        // Changed from outside: an import, or the defaults.
        .onChange(of: lines) { if Self.clean(rows) != lines { rows = lines.map { Row(text: $0) } } }
    }
}

/// As tall as its content, and scrolls when that would not fit the screen.
private struct SettingsForm: ViewModifier {
    @State private var tall = false
    private static let most: CGFloat = 640

    func body(content: Content) -> some View {
        content.formStyle(.grouped).frame(width: 560)
            .fixedSize(horizontal: false, vertical: !tall)
            .frame(height: tall ? Self.most : nil)
            .background(GeometryReader { g in Color.clear.onAppear { check(g.size.height) }.onChange(of: g.size.height) { check(g.size.height) } })
    }
    private func check(_ height: CGFloat) { if height > Self.most { tall = true } }
}

private extension View {
    func settingsForm() -> some View { modifier(SettingsForm()) }
    func settingsNote() -> some View { font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
}

// MARK: Window

/// The standard macOS settings window: a toolbar with one tab per topic.
@MainActor
public final class SettingsWindow: NSObject, NSWindowDelegate {
    public let model: SettingsModel
    public let window: NSWindow
    private let tabs = Tabs()

    /// AppKit selects the first text field of a tab. One stray key would then replace a rule.
    private final class Tabs: NSTabViewController {
        override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
            super.tabView(tabView, didSelect: item)
            clearFocus()
        }
        override func viewDidAppear() { super.viewDidAppear(); clearFocus() }
        private func clearFocus() { DispatchQueue.main.async { [weak self] in self?.view.window?.makeFirstResponder(nil) } }
    }

    public init(model: SettingsModel) {
        self.model = model
        tabs.tabStyle = .toolbar
        window = NSWindow(contentViewController: tabs)
        super.init()
        add("General", "gearshape", GeneralSettings(model: model))
        add("Shortcuts", "keyboard", ShortcutSettings(model: model))
        add("Style", "text.quote", StyleSettings(model: model))
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
    }

    private func add<V: View>(_ title: String, _ symbol: String, _ view: V) {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = .preferredContentSize
        host.title = title
        let item = NSTabViewItem(viewController: host)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        tabs.addTabViewItem(item)
    }

    public func select(_ index: Int) { tabs.selectedTabViewItemIndex = index }

    public func windowWillClose(_ notification: Notification) {
        window.makeFirstResponder(nil)
        model.flush()
    }

    /// Render offscreen for `prose snapshot --settings N`.
    public func renderForSnapshot(tab: Int) -> NSImage? {
        select(tab)
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderBack(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        guard let view = window.contentView?.superview, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(rep)
        return image
    }
}
#endif
