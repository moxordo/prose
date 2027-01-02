#if canImport(AppKit)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// C-compatible CGEventTap callback (no Swift context capture). 34 == pressure.
private func proseTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    // Log the actual force fields on every event so we can see whether a
    // force-click ever surfaces stage>=2 or an elevated pressure anywhere.
    let ns = NSEvent(cgEvent: event)
    let stage = ns?.stage ?? -1
    let nsPressure = ns.map { String(format: "%.2f", $0.pressure) } ?? "?"
    let mouseField = String(format: "%.2f", event.getDoubleValueField(.mouseEventPressure))
    let name: String
    switch type.rawValue {
    case 34: name = "pressure"
    case UInt32(CGEventType.leftMouseDown.rawValue): name = "leftMouseDown"
    case UInt32(CGEventType.leftMouseDragged.rawValue): name = "leftMouseDragged"
    default: name = "type\(type.rawValue)"
    }
    Log.write("  [CGtap \(name)] stage=\(stage) nsPressure=\(nsPressure) mouseField=\(mouseField)")
    return Unmanaged.passUnretained(event)
}

/// The menu-bar (LSUIElement/accessory) application. Owns the status item, the
/// triggers, and the pipeline. No Dock icon, no main window.
@MainActor
public final class MenuBarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var config: ProseConfig
    private var statusItem: NSStatusItem?
    private var rewriteMenuItem: NSMenuItem?
    private var providerMenuItem: NSMenuItem?
    private var modelMenuItem: NSMenuItem?
    private var accessibilityMenuItem: NSMenuItem?
    private var hotkeyTrigger: HotkeyTrigger?
    private var pipeline: RewritePipeline?
    private var presenter: PanelPresenter?
    private var capture: SelectionCapturing?
    private var forceClick: ForceClickTrigger?
    private var trustTimer: Timer?
    private let setup = SetupModel()
    private var setupWindow: NSWindow?
    private var aiCheck: Task<Void, Never>?
    private var loginMenuItem: NSMenuItem?
    private var updateMenuItem: NSMenuItem?
    private var available: String?
    private var updateChecked: Date?
    private var updating = false
    private var settings: SettingsWindow?
    private var recordMonitors: [Any] = []
    private var recordTap: CFMachPort?
    private var liveCoach: LiveCoach?
    private var coachMenuItem: NSMenuItem?
    private var composer: ComposerPanel?
    private var composerTrigger: HotkeyTrigger?
    private var composerMenuItem: NSMenuItem?

    public init(config: ProseConfig) {
        self.config = config
        super.init()
    }

    /// Boot the app run loop as a menu-bar accessory.
    public static func launch(config: ProseConfig) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = MenuBarApp(config: config)
        app.delegate = delegate
        objc_setAssociatedObject(app, "prose.delegate", delegate, .OBJC_ASSOCIATION_RETAIN)
        app.run()
        fatalError("NSApplication.run returned")
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        Log.startSession("Prose launch — accessibility=\(Permissions.isAccessibilityTrusted) signature=\(Permissions.signature.summary) policy=\(NSApp.activationPolicy().rawValue)")
        setupStatusItem()

        self.presenter = PanelPresenter()
        self.capture = CompositeCapture([AXSelectionCapture(), ClipboardCopyCapture()])
        buildPipeline()

        armForceClickIfWanted()
        armHotkey()
        composer = ComposerPanel(config: config)
        armComposer()
        setupLiveCoach()

        if ProcessInfo.processInfo.environment["PROSE_SUPPRESS_AX_PROMPT"] != "1" { showSetupIfNeeded() }
        // scripts/test-install.sh: update as the menu item would.
        if ProcessInfo.processInfo.environment["PROSE_SMOKE_UPDATE"] == "1" {
            Updater.install { Log.write("smoke update: \($0)"); NSApp.terminate(nil) }
        }

        if let seconds = ProcessInfo.processInfo.environment["PROSE_SMOKE_EXIT_SECONDS"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { NSApp.terminate(nil) }
        }
    }

    /// (Re)install the force-click detectors bound to the current pipeline. Called
    /// at launch and again once Accessibility is granted (so the tap gets trust).
    private func buildPipeline() {
        guard let presenter, let capture else { return }
        pipeline = RewritePipeline(capture: capture, rewriter: makeRewriter(config: config), presenter: presenter)
    }

    /// (Re)register the global rewrite hotkey. Called at launch and whenever the
    /// user changes it in Preferences — Carbon `RegisterEventHotKey` needs no
    /// Accessibility, so this always takes effect immediately.
    private func armHotkey() {
        hotkeyTrigger?.stop()
        let trigger = HotkeyTrigger(config: config.hotkey)
        trigger.start { [weak self] in
            Log.write("trigger: hotkey (\(self?.config.hotkey.label ?? "")) fired")
            self?.pipeline?.run()
        }
        hotkeyTrigger = trigger
        Log.write("hotkey armed: \(config.hotkey.label)")
    }

    private func armComposer() {
        composerTrigger?.stop()
        let trigger = HotkeyTrigger(config: config.composer.hotkey)
        trigger.start { [weak self] in self?.composer?.toggle() }
        composerTrigger = trigger
        Log.write("composer armed: \(config.composer.hotkey.label)")
    }

    @objc private func openComposer() {
        // Let the menu close first, or it takes the keyboard back.
        DispatchQueue.main.async { [weak self] in self?.composer?.show() }
    }

    /// Create the Live Coach. It runs only when `coach.enabled` is true.
    private func setupLiveCoach() {
        let coach = LiveCoach(config: config)
        coach.onBusy = { [weak self] busy in self?.setBusyIcon(busy) }
        liveCoach = coach
        if config.coach.enabled { coach.start() }
    }

    /// Swap the menu-bar glyph while the coach waits on the model.
    private func setBusyIcon(_ busy: Bool) {
        let name = busy ? "sparkles" : "wand.and.stars"
        if let image = NSImage(systemSymbolName: name, accessibilityDescription: "Prose") {
            image.isTemplate = true
            statusItem?.button?.image = image
        }
    }

    @objc private func toggleLiveCoach() {
        var updated = config
        updated.coach.enabled.toggle()
        ConfigLoader.save(updated)
        config = ConfigLoader.load()
        liveCoach?.update(config: config)
        settings?.model.adopt(config)
        refreshMenuItems()
        Log.write("coach: toggled \(config.coach.enabled ? "on" : "off") from menu")
        if config.coach.enabled && !Permissions.isAccessibilityTrusted {
            Permissions.ensureAccessibility(prompt: true)
            startTrustPolling()
        }
    }

    private func armForceClickIfWanted() {
        if config.forceClickEnabled, forceClick == nil {
            forceClick = ForceClickTrigger()
            armForceClick()
        } else if !config.forceClickEnabled, let fc = forceClick {
            fc.stop()
            forceClick = nil
            Log.write("force-click off")
        }
    }

    private func armForceClick() {
        guard let fc = forceClick else { return }
        fc.stop()
        fc.start { [weak self] in
            Log.write("trigger: force-click fired")
            self?.pipeline?.run()
        }
        Log.write("force-click armed: nsEvent=\(fc.globalMonitorInstalled) cgTap=\(fc.tapInstalled) trusted=\(Permissions.isAccessibilityTrusted)")
    }

    // MARK: Settings

    @objc private func openSettings() {
        if settings == nil {
            let model = SettingsModel(config: config)
            model.onChange = { [weak self] in self?.applySettings($0) }
            model.onKey = { [weak self] in
                guard let self else { return }
                self.applySettings(self.config)
                self.checkAI()
            }
            model.onLogin = { [weak self] in self?.setLoginItem($0) }
            model.onRetry = { [weak self] in self?.checkAI() }
            settings = SettingsWindow(model: model)
        }
        settings?.model.adopt(config)
        settings?.model.loginItem = LoginItem.isOn
        checkAI()
        NSApp.activate(ignoringOtherApps: true)
        settings?.window.makeKeyAndOrderFront(nil)
    }

    private func applySettings(_ updated: ProseConfig) {
        let old = config
        ConfigLoader.save(updated)
        // Reload so the Keychain-resolved API key is re-attached, then rebuild.
        config = ConfigLoader.load()
        settings?.model.adopt(config)
        armForceClickIfWanted()
        buildPipeline()
        armHotkey()  // hotkey may have changed
        composer?.update(config: config)
        armComposer()
        liveCoach?.update(config: config)
        refreshMenuItems()
        let aiChanged = old.provider != config.provider || old.model != config.model || old.composer.model != config.composer.model
            || old.ollamaBaseURL != config.ollamaBaseURL || old.apiKey != config.apiKey
        if aiChanged, setupWindow?.isVisible == true || settings?.window.isVisible == true { checkAI() }
        Log.write("settings saved: rules=\(config.rules.count) prefs=\(config.preferences.count) provider=\(config.provider.rawValue) model=\(config.model) hotkey=\(config.hotkey.label)")
    }

    // MARK: Moving settings between Macs

    @objc private func exportSettings() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = PortableSettings.defaultFileName
        panel.message = "API keys are not included. They stay in this Mac's Keychain."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try PortableSettings.export(config).write(to: url, options: .atomic)
            Log.write("settings exported")
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func importSettings() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "This replaces the settings on this Mac. Prose keeps a backup of the current ones."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let imported = try PortableSettings.install(Data(contentsOf: url))
            applySettings(imported)
            Task { @MainActor in
                guard let problem = await BackendCheck.problem(with: self.config) else { return }
                let alert = NSAlert()
                alert.messageText = "Settings imported, but the backend is not ready"
                alert.informativeText = problem
                alert.runModal()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func startTrustPolling() {
        trustTimer?.invalidate()
        trustTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                guard Permissions.isAccessibilityTrusted else { return }
                timer.invalidate()
                self.trustTimer = nil
                Log.write("accessibility granted at runtime → re-arming force-click")
                self.armForceClick()
                self.setup.accessibility = true
                self.setup.showReset = false
                self.refreshMenuItems()
                if let window = self.setupWindow, window.isVisible {
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    // MARK: Status item

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let image = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: "Prose") {
                image.isTemplate = true
                button.image = image
            } else {
                button.title = "✨"
            }
            button.toolTip = "Prose — rewrite selection (\(config.hotkey.label))"
        }
        item.isVisible = true
        Log.write("statusItem: button=\(item.button != nil) hasImage=\(item.button?.image != nil) frame=\(item.button?.frame ?? .zero)")

        let menu = NSMenu()
        menu.delegate = self  // refresh dynamic items each time the menu opens
        let composerItem = action("New Prompt", #selector(openComposer))
        menu.addItem(composerItem)
        composerMenuItem = composerItem
        let rewriteItem = action("Rewrite Selection", #selector(triggerNow))
        menu.addItem(rewriteItem)
        rewriteMenuItem = rewriteItem
        let coachItem = action("Live Coach (suggest at typing pauses)", #selector(toggleLiveCoach))
        menu.addItem(coachItem)
        coachMenuItem = coachItem
        menu.addItem(.separator())
        menu.addItem(action("Setup…", #selector(openSetup)))
        menu.addItem(action("Settings…", #selector(openSettings), key: ","))
        menu.addItem(action("Export Settings…", #selector(exportSettings)))
        menu.addItem(action("Import Settings…", #selector(importSettings)))
        menu.addItem(.separator())

        let providerItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        providerItem.isEnabled = false
        menu.addItem(providerItem)
        providerMenuItem = providerItem

        let modelItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        modelItem.isEnabled = false
        menu.addItem(modelItem)
        modelMenuItem = modelItem

        let axItem = action("⚠️ Grant Accessibility…", #selector(openSetup))
        menu.addItem(axItem)
        accessibilityMenuItem = axItem

        menu.addItem(.separator())
        let loginMenuItem = action("Open at Login", #selector(toggleLoginItem))
        menu.addItem(loginMenuItem)
        self.loginMenuItem = loginMenuItem
        let updateItem = action("", #selector(updateClicked))
        menu.addItem(updateItem)
        updateMenuItem = updateItem
        let help = NSMenu()
        help.addItem(action("Open Log", #selector(openLog)))
        help.addItem(action("Reset Accessibility Grant…", #selector(resetAccessibilityGrant)))
        help.addItem(action("Record Force-Click Test (20 s)", #selector(recordForceClickTest)))
        let helpItem = NSMenuItem(title: "Troubleshooting", action: nil, keyEquivalent: "")
        helpItem.submenu = help
        menu.addItem(helpItem)
        menu.addItem(.separator())
        menu.addItem(action("Quit Prose", #selector(quit), key: "q"))

        item.menu = menu
        statusItem = item
        refreshMenuItems()
    }

    /// Update the provider / model / Accessibility lines to reflect *current*
    /// state — the Accessibility grant, in particular, can flip after launch.
    private func refreshMenuItems() {
        rewriteMenuItem?.title = "Rewrite Selection  (\(config.hotkey.label))"
        composerMenuItem?.title = "New Prompt  (\(config.composer.hotkey.label))"
        coachMenuItem?.state = config.coach.enabled ? .on : .off
        providerMenuItem?.title = config.provider.displayName
        modelMenuItem?.title = "Model: \(config.model.isEmpty ? "default" : config.model)"
        let trusted = Permissions.isAccessibilityTrusted
        accessibilityMenuItem?.isHidden = trusted
        loginMenuItem?.state = LoginItem.isOn ? .on : .off
        updateMenuItem?.title = updating ? "Updating…" : available.map { "Update to \($0)" } ?? "Check for Updates…"
        updateMenuItem?.isEnabled = !updating
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    // NSMenuDelegate: refresh live state (esp. the Accessibility grant) on open.
    public func menuNeedsUpdate(_ menu: NSMenu) {
        refreshMenuItems()
        checkForUpdate()
    }

    // MARK: Setup

    /// Opens by itself until the setup is complete. Later from the menu.
    private func showSetupIfNeeded() {
        let welcomed = UserDefaults.standard.bool(forKey: "prose.welcomed")
        guard !Permissions.isAccessibilityTrusted || !welcomed else { return }
        openSetup()
    }

    @objc private func openSetup() {
        UserDefaults.standard.set(true, forKey: "prose.welcomed")
        if setupWindow == nil {
            let view = SetupView(
                model: setup,
                allow: { [weak self] in self?.allowAccessibility() },
                reset: { [weak self] in self?.resetAccessibilityGrant() },
                chooseAI: { [weak self] in self?.openSettings() },
                retryAI: { [weak self] in self?.checkAI() },
                setLogin: { [weak self] in self?.setLoginItem($0) },
                importSettings: { [weak self] in self?.importSettings() },
                done: { [weak self] in self?.setupWindow?.close() })
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Prose"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            setupWindow = window
        }
        setup.accessibility = Permissions.isAccessibilityTrusted
        setup.loginItem = LoginItem.isOn
        checkAI()
        if !setup.accessibility { startTrustPolling() }
        NSApp.activate(ignoringOtherApps: true)
        setupWindow?.makeKeyAndOrderFront(nil)
    }

    private func checkAI() {
        setup.hotkey = config.composer.hotkey.label
        setup.aiName = config.provider.displayName
        setup.ai = .checking
        settings?.model.ai = .checking
        aiCheck?.cancel()
        let config = self.config
        aiCheck = Task { [weak self] in
            let problem = await BackendCheck.liveProblem(with: config)
            guard !Task.isCancelled else { return }
            Log.write("setup: AI \(problem ?? "ready")")
            self?.setup.ai = problem.map { .problem($0) } ?? .ready
            self?.settings?.model.ai = problem.map { .problem($0) } ?? .ready
        }
    }

    private func allowAccessibility() {
        openAccessibility()
        startTrustPolling()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            if !Permissions.isAccessibilityTrusted { self?.setup.showReset = true }
        }
    }

    private func setLoginItem(_ on: Bool) {
        do {
            try LoginItem.set(on)
            setup.loginProblem = nil
        } catch {
            setup.loginProblem = "macOS refused: \(error.localizedDescription)"
        }
        setup.loginItem = LoginItem.isOn
        settings?.model.loginItem = LoginItem.isOn
        refreshMenuItems()
        Log.write("login item: \(LoginItem.isOn)")
    }

    @objc private func toggleLoginItem() { setLoginItem(!LoginItem.isOn) }

    // MARK: Updates

    /// Looks for a release when the menu opens, at most once a day.
    private func checkForUpdate() {
        guard available == nil, updateChecked.map({ Date().timeIntervalSince($0) > 86_400 }) ?? true else { return }
        updateChecked = Date()
        Task { [weak self] in
            guard let latest = try? await Updater.latest(), Updater.isNewer(latest, than: ProseVersion.current) else { return }
            self?.available = latest
            self?.refreshMenuItems()
        }
    }

    @objc private func updateClicked() {
        if available != nil { return startUpdate() }
        Task { [weak self] in
            let text: String
            do {
                let latest = try await Updater.latest()
                if Updater.isNewer(latest, than: ProseVersion.current) {
                    self?.available = latest
                    self?.startUpdate()
                    return
                }
                text = "Prose \(ProseVersion.current) is the latest version."
            } catch { text = "Prose could not check for updates. \(error.localizedDescription)" }
            self?.tell(text)
        }
    }

    private func startUpdate() {
        guard !updating else { return }
        updating = true
        refreshMenuItems()
        Updater.install { [weak self] reason in
            self?.updating = false
            self?.refreshMenuItems()
            self?.tell("Prose was not updated. Your current version still works.", reason)
        }
    }

    private func tell(_ text: String, _ detail: String = "") {
        let alert = NSAlert()
        alert.messageText = text
        alert.informativeText = detail
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: Actions

    @objc private func triggerNow() { pipeline?.run() }

    /// A grant from an older build shows as ON yet doesn't apply to this
    /// binary; drop it so the system prompt and the Settings toggle start clean.
    @objc private func resetAccessibilityGrant() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.moxordo.prose"
        let ok = Permissions.resetAccessibilityGrant(bundleID: bundleID)
        Log.write("accessibility grant reset (\(bundleID)): \(ok ? "ok" : "FAILED") — signature=\(Permissions.signature.summary)")
        startTrustPolling()
        openAccessibility()
    }

    @objc private func openAccessibility() {
        Permissions.ensureAccessibility(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(Log.fileURL)
    }

    /// Install raw monitors + a CGEventTap and log every pressure/mouse event for
    /// 20s. Because this runs inside the AX-trusted app, it reveals the truth about
    /// whether force-click is delivered globally — which an untrusted CLI cannot.
    @objc private func recordForceClickTest() {
        Log.write("── RECORD force-click test (20s) — accessibility=\(Permissions.isAccessibilityTrusted) ──")
        let originalImage = statusItem?.button?.image
        statusItem?.button?.image = nil
        statusItem?.button?.title = "◉ REC"

        let p = NSEvent.addGlobalMonitorForEvents(matching: [.pressure]) { e in
            Log.write("  [NSEvent pressure] stage=\(e.stage) pressure=\(String(format: "%.2f", e.pressure))")
        }
        let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { e in
            Log.write("  [NSEvent leftMouseDown] stage=\(e.stage)")
        }
        recordMonitors = [p, m].compactMap { $0 }

        let mask: CGEventMask = (1 << 34)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
        if let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                       options: .listenOnly, eventsOfInterest: mask,
                                       callback: proseTapCallback, userInfo: nil) {
            let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            recordTap = tap
            Log.write("  CGEventTap installed")
        } else {
            Log.write("  CGEventTap FAILED (needs Accessibility)")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self else { return }
            self.recordMonitors.forEach { NSEvent.removeMonitor($0) }
            self.recordMonitors = []
            if let t = self.recordTap { CGEvent.tapEnable(tap: t, enable: false) }
            self.recordTap = nil
            self.statusItem?.button?.title = ""
            self.statusItem?.button?.image = originalImage
            Log.write("── RECORD done ── (force-click a few times above? check the lines)")
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

private extension NSMenu {
    func addItem(disabled title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        addItem(item)
    }
}
#endif
