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
    private var triggers: [TriggerSource] = []
    private var forceClick: ForceClickTrigger?
    private var trustTimer: Timer?
    private var resetAccessibilityMenuItem: NSMenuItem?
    private var settingsWindow: NSWindow?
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

        if config.forceClickEnabled {
            let fc = ForceClickTrigger()
            self.forceClick = fc
            armForceClick()
            triggers.append(fc)
        }
        armHotkey()
        composer = ComposerPanel(config: config)
        armComposer()
        setupLiveCoach()

        let suppressUI = ProcessInfo.processInfo.environment["PROSE_SUPPRESS_AX_PROMPT"] == "1"
        if !suppressUI {
            showWelcomeIfNeeded()
            if !Permissions.isAccessibilityTrusted {
                Permissions.ensureAccessibility(prompt: true)
                // A CGEventTap created while untrusted stays dead; re-arm it the
                // moment the user grants Accessibility, so no relaunch is needed.
                startTrustPolling()
            }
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
        refreshMenuItems()
        Log.write("coach: toggled \(config.coach.enabled ? "on" : "off") from menu")
        if config.coach.enabled && !Permissions.isAccessibilityTrusted {
            Permissions.ensureAccessibility(prompt: true)
            startTrustPolling()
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
        if let window = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let view = SettingsView(
            config: config,
            onSave: { [weak self] updated in self?.applySettings(updated) },
            onClose: { [weak self] in self?.settingsWindow?.close() }
        )
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Prose Preferences"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        settingsWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func applySettings(_ updated: ProseConfig) {
        ConfigLoader.save(updated)
        // Reload so the Keychain-resolved API key is re-attached, then rebuild.
        config = ConfigLoader.load()
        buildPipeline()
        armHotkey()  // hotkey may have changed
        composer?.update(config: config)
        armComposer()
        liveCoach?.update(config: config)
        refreshMenuItems()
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
            // An open Preferences window holds the old values; saving it would undo the import.
            settingsWindow?.close()
            settingsWindow = nil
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
                self.refreshMenuItems()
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
        menu.addItem(action("Preferences…", #selector(openSettings), key: ","))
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

        let axItem = action("", #selector(openAccessibility))
        menu.addItem(axItem)
        accessibilityMenuItem = axItem
        let resetItem = action("Reset Accessibility grant & re-prompt…", #selector(resetAccessibilityGrant))
        menu.addItem(resetItem)
        resetAccessibilityMenuItem = resetItem

        menu.addItem(.separator())
        menu.addItem(action("Record force-click test (20s)", #selector(recordForceClickTest)))
        menu.addItem(action("Open Log", #selector(openLog)))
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
        accessibilityMenuItem?.title = trusted ? "Accessibility: granted ✓" : "⚠️ Grant Accessibility…"
        resetAccessibilityMenuItem?.isHidden = trusted
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    // NSMenuDelegate: refresh live state (esp. the Accessibility grant) on open.
    public func menuNeedsUpdate(_ menu: NSMenu) {
        refreshMenuItems()
    }

    // MARK: Welcome

    private func showWelcomeIfNeeded() {
        let trusted = Permissions.isAccessibilityTrusted
        let welcomed = UserDefaults.standard.bool(forKey: "prose.welcomed")
        // Nag until setup is complete; once trusted and welcomed, stay quiet.
        guard !trusted || !welcomed else { return }
        UserDefaults.standard.set(true, forKey: "prose.welcomed")

        let alert = NSAlert()
        alert.messageText = "Prose is running ✨"
        let signature = Permissions.signature
        let staleNote = signature.adHoc
            ? "this build is ad-hoc signed, so the grant resets on every rebuild"
            : "this build is signed as “\(signature.summary)”, so from now on the grant persists across rebuilds"
        let axLine = trusted
            ? "Accessibility: granted ✓"
            : """
            ⚠️ Accessibility is NOT granted — it's required to read your selection and to trigger on force-click.
            If Prose already shows as ON in the list, that grant belongs to an older build (\(staleNote)). Use “Reset & re-grant”, then switch Prose on again. No relaunch needed — Prose re-arms itself.
            """
        alert.informativeText = """
            Press \(config.composer.hotkey.label) in any app to write a prompt.
            Select text, then press \(config.hotkey.label) or force-click it, to get a clearer rewrite.

            The ✨ icon lives in your menu bar (it may be hidden behind the notch if your menu bar is full). Use it to trigger a rewrite or quit.

            \(axLine)

            Diagnostics log: ~/Library/Logs/Prose.log
            """
        NSApp.activate(ignoringOtherApps: true)
        if !trusted {
            alert.addButton(withTitle: "Open Accessibility Settings")
            alert.addButton(withTitle: "Reset & re-grant")
            alert.addButton(withTitle: "Later")
            switch alert.runModal() {
            case .alertFirstButtonReturn: openAccessibility()
            case .alertSecondButtonReturn: resetAccessibilityGrant()
            default: break
            }
        } else {
            alert.addButton(withTitle: "Got it")
            alert.runModal()
        }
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
