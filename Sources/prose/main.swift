import Foundation
import ProseKit
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Tiny arg parser

let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first.map { $0.hasPrefix("-") ? "run" : $0 } ?? "run"

func flag(_ name: String) -> String? {
    guard let idx = arguments.firstIndex(of: name), idx + 1 < arguments.count else { return nil }
    return arguments[idx + 1]
}
func hasFlag(_ name: String) -> Bool { arguments.contains(name) }

let sampleText = "i think we should maybe consider possibly doing the deploy later tonight if thats ok with everyone and nobody objects to it"

func resolveConfig() -> ProseConfig {
    // Inject CLI overrides through the env so ConfigLoader does the provider +
    // key resolution consistently.
    var env = ProcessInfo.processInfo.environment
    if let p = flag("--provider") { env["PROSE_PROVIDER"] = p }
    if hasFlag("--local") {
        env["PROSE_PROVIDER"] = "ollama"
        env["PROSE_OLLAMA_URL"] = "http://localhost:11434"
        env["PROSE_MODEL"] = "llama3.2:3b"
    }
    if let url = flag("--url") { env["PROSE_OLLAMA_URL"] = url }
    if let model = flag("--model") { env["PROSE_MODEL"] = model }

    var config = ConfigLoader.load(environment: env)
    // Switching provider on the CLI without an explicit model → provider default.
    if flag("--provider") != nil, flag("--model") == nil {
        config.model = config.provider.defaultModel
    }
    if hasFlag("--local") { config.apiKey = nil }
    return config
}

func printUsage() {
    print("""
    prose \(ProseVersion.current) — select text, press a hotkey, get a clearer rewrite

    USAGE:
      prose [run]                 Launch the menu-bar app (default)
      prose selftest [opts]       Headless: capture→rewrite→stdout with the configured backend
      prose capture-test          Print the currently selected text (needs Accessibility)
      prose coach-test [opts]     Headless Live Coach: coach a draft with the coach backend
      prose coach-probe [--delay S]  After S seconds (default 3), print what the coach reads
                                  from the focused field (needs Accessibility)
      prose snapshot [--out P]    Render the panel UI to a PNG (default /tmp/prose-panel.png)
                                  --coach renders the Live Coach panel instead
                                  --composer renders the prompt popup [--text T] [--quiet|--long] [--preview] [--window]
      prose config                Show resolved configuration (key redacted)
      prose export [FILE]         Write settings as JSON (stdout without FILE; no API keys)
      prose import FILE           Replace this Mac's settings; the old ones are backed up
      prose version

    OPTIONS (selftest):
      --text "…"       Text to rewrite (default: a messy sample)
      --provider P     ollama | anthropic | openai | claude-subscription | codex-subscription
      --local          Force local Ollama (http://localhost:11434, llama3.2:3b)
      --model M        Override model
      --url U          Override Ollama base URL

    OPTIONS (coach-test): --text, --provider, --model as above, plus
      --app BUNDLE_ID  App the draft is typed in (default com.mitchellh.ghostty)
      --window TITLE   Window title to pass as context
    """)
}

// MARK: - Commands

@MainActor
func runSelftest() async -> Int32 {
    let config = resolveConfig()
    let text = flag("--text") ?? sampleText
    let keyState = (config.apiKey?.isEmpty == false) ? "set" : (config.provider.needsKey ? "MISSING" : "n/a")
    FileHandle.standardError.write(Data("prose selftest → \(config.provider.displayName) model=\(config.model.isEmpty ? "default" : config.model) key=\(keyState)\n".utf8))
    let presenter = StdoutPresenter()
    let pipeline = RewritePipeline(
        capture: FixedTextCapture(text),
        rewriter: makeRewriter(config: config),
        presenter: presenter
    )
    await pipeline.runAndWait()
    return presenter.failed ? 1 : 0
}

let sampleDraft = "look at the prose app and add a feature that watches what i type and suggests a better prompt"

@MainActor
func runCoachTest() async -> Int32 {
    var config = resolveConfig()
    // CLI --provider/--model pick the coach backend directly.
    if let p = flag("--provider").flatMap(LLMProvider.init(rawValue:)) { config.coach.provider = p }
    if let m = flag("--model") { config.coach.model = m }
    let backend = config.coachBackendConfig(keyLookup: { ConfigLoader.resolveKey(for: $0) })
    let bundleID = flag("--app") ?? "com.mitchellh.ghostty"
    let context = CoachContext(
        appName: bundleID.split(separator: ".").last.map(String.init) ?? bundleID,
        bundleID: bundleID,
        windowTitle: flag("--window") ?? "",
        isTerminal: config.coach.isTerminal(bundleID))
    let draft = flag("--text") ?? sampleDraft
    let message = CoachRequest.message(draft: draft, context: context)
    FileHandle.standardError.write(Data("prose coach-test → \(backend.provider.displayName) model=\(backend.model.isEmpty ? "default" : backend.model)\n".utf8))

    let started = Date()
    do {
        let raw = try await makeRewriter(config: backend).rewrite(message)
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        print("── draft ──\n\(draft)")
        switch CoachSuggestion.parse(raw) {
        case .noChange?:
            print("── coach (\(ms)ms) ──\nLGTM: no change suggested")
        case .improved(let intent, let missing, let text)?:
            print("── coach (\(ms)ms) ──")
            if let intent { print("Goal:  \(intent)") }
            if let missing { print("Added: \(missing)") }
            print("── suggestion ──\n\(text)")
        case nil:
            print("── raw (unparsed) ──\n\(raw)")
            return 1
        }
        return 0
    } catch {
        FileHandle.standardError.write(Data("coach error: \(error.localizedDescription)\n".utf8))
        return 1
    }
}

@MainActor
func runConfig() async {
    let config = resolveConfig()
    let hasKey = (config.apiKey?.isEmpty == false)
    print("""
    provider:   \(config.provider.displayName)  (\(config.provider.rawValue))
    model:      \(config.model.isEmpty ? "(provider default)" : config.model)
    apiKey:     \(hasKey ? "set (Keychain/env)" : (config.provider.needsKey ? "MISSING" : "not needed"))
    endpoint:   \(config.provider == .ollama ? config.normalizedBaseURL : "(provider default)")
    temperature:\(config.temperature)
    rules:      \(config.rules.count)   preferences: \(config.preferences.count)
    hotkey:     \(config.hotkey.label)
    forceClick: \(config.forceClickEnabled)
    configFile: \(ConfigLoader.defaultPath.path)
    """)
    print("backend:    \(await BackendCheck.problem(with: config) ?? "ready")")
    #if canImport(AppKit)
    print("accessibility: \(Permissions.isAccessibilityTrusted ? "granted" : "NOT granted")")
    #endif
}

func runExport() -> Int32 {
    do {
        // File settings only: env overrides belong to this shell, not to the next Mac.
        let data = try PortableSettings.export(ConfigLoader.load(environment: [:]))
        if arguments.count > 1 {
            try data.write(to: URL(fileURLWithPath: arguments[1]), options: .atomic)
            print("exported settings to \(arguments[1]) (API keys are not included)")
        } else {
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        }
        return 0
    } catch {
        FileHandle.standardError.write(Data("export failed: \(error.localizedDescription)\n".utf8))
        return 1
    }
}

func runImport() async -> Int32 {
    guard arguments.count > 1 else {
        FileHandle.standardError.write(Data("usage: prose import FILE\n".utf8))
        return 2
    }
    do {
        try PortableSettings.install(Data(contentsOf: URL(fileURLWithPath: arguments[1])))
        let config = ConfigLoader.load()
        print("imported settings: \(config.rules.count) rules, \(config.preferences.count) preferences, \(config.provider.displayName)")
        if let problem = await BackendCheck.problem(with: config) { print("backend not ready: \(problem)") }
        print("If Prose is running, quit and reopen it to apply them.")
        return 0
    } catch {
        FileHandle.standardError.write(Data("import failed: \(error.localizedDescription)\n".utf8))
        return 1
    }
}

#if canImport(AppKit)
@MainActor
func runCaptureTest() async -> Int32 {
    guard Permissions.isAccessibilityTrusted else {
        FileHandle.standardError.write(Data("Accessibility not granted — capture requires it.\n".utf8))
        return 2
    }
    let capture = CompositeCapture([AXSelectionCapture(), ClipboardCopyCapture()])
    if let text = await capture.capturedSelection() {
        print("captured (\(text.count) chars):")
        print(text)
        return 0
    } else {
        FileHandle.standardError.write(Data("no selection captured\n".utf8))
        return 1
    }
}

@MainActor
func runCoachProbe() -> Int32 {
    guard Permissions.isAccessibilityTrusted else {
        FileHandle.standardError.write(Data("Accessibility not granted to this terminal — grant it, or use the menu-bar app's log.\n".utf8))
        return 2
    }
    let delay = flag("--delay").flatMap(Double.init) ?? 3
    FileHandle.standardError.write(Data("focus the field to probe; reading in \(delay)s…\n".utf8))
    Thread.sleep(forTimeInterval: delay)
    let coach = ConfigLoader.load().coach
    guard let app = NSWorkspace.shared.frontmostApplication else { print("no frontmost app"); return 1 }
    let terminal = coach.isTerminal(app.bundleIdentifier)
    print("app:       \(app.localizedName ?? "?") (\(app.bundleIdentifier ?? "?"))  allowed=\(coach.isAllowed(app.bundleIdentifier)) terminal=\(terminal)")
    guard let field = FocusedFieldReader.read(app: app, visibleOnly: terminal) else {
        print("field:     none readable (no AX value on the focused element)")
        return 1
    }
    print("window:    \(field.windowTitle)")
    print("role:      \(field.role)  secure=\(field.isSecure)  caret=\(field.caret.map(String.init) ?? "?")  chars=\(field.value.count)")
    print("caretRect: \(FocusedFieldReader.caretRect(of: field).map { NSStringFromRect($0) } ?? "unknown")")
    if let draft = DraftExtractor.extract(value: field.value, caret: field.caret, terminal: terminal, maxCharacters: coach.maxCharacters) {
        print("draft (\(draft.isWholeValue ? "whole field" : "partial"), \(draft.text.count) chars):\n\(draft.text)")
    } else {
        print("draft:     none\(terminal ? " (no Claude Code prompt box found in the visible text)" : "")")
        print("── last 15 lines read ──")
        print(field.value.components(separatedBy: "\n").suffix(15).joined(separator: "\n"))
    }
    return 0
}

@MainActor
func runSnapshot() -> Int32 {
    let out = flag("--out") ?? "/tmp/prose-panel.png"
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    app.finishLaunching()
    let image: NSImage?
    if let tab = flag("--settings").flatMap(Int.init) {
        var config = ProseConfig.default
        config.provider = flag("--provider").flatMap(LLMProvider.init(rawValue:)) ?? .claudeSubscription
        config.model = config.provider.defaultModel
        if let n = flag("--rules").flatMap(Int.init) { config.rules = (1...n).map { "Sample rule \($0)" } }
        let model = SettingsModel(config: config)
        model.ai = .ready
        image = SettingsWindow(model: model).renderForSnapshot(tab: tab)
    } else if hasFlag("--setup") {
        image = SetupSnapshot.render(done: !hasFlag("--todo"))
    } else if hasFlag("--composer") {
        let good = PromptReading(goal: "approve it and have it shipped", levels: [.clear: 3, .complete: 3, .correct: 3, .prose: 3])
        let short = PromptReading(
            goal: "check that the last change works", unclear: "which change", levels: [.clear: 1, .complete: 1, .correct: 3, .prose: 3],
            fixes: [.clear: "Names the last change", .complete: "Asks for proof that it works"],
            better: "Does ⟦the last change⟧ work properly now? ⟦Run it and show me the result.⟧")
        let long = PromptReading(
            goal: "find the best countries for a recipe app", unclear: "your budget", levels: [.clear: 3, .complete: 2, .correct: 2, .prose: 2],
            fixes: [.complete: "Asks for a ranked shortlist with evidence", .correct: "Checks the download figure first", .prose: "Puts the task first and cuts repetition"],
            better: "Survey recipe apps on the App Store and Google Play in every major market, then plan the best opportunities with me.\n\nI assume the same product can work in many countries with local recipes. ⟦Test this instead of taking it as given.⟧ One example app claims 40,000 downloads a month. ⟦Check that figure first.⟧\n\nUse parallel agents, one per region. ⟦Return a ranked list of five countries, with demand, competition, price, and sources for each.⟧ Wait for my pick before you plan further.")
        let longText = "I want to look at recipe apps. I think there are many countries where the same app could work, if we only change the recipes, and most of the apps there are old. For example there is one app that gets 40,000 downloads a month just from simple local recipes.\n\nHence, I need you to do a wide survey of both the App Store and Google Play in all major countries and plan out with me potential opportunities in those markets. Parallelize with as many agents as you need, and make sure to use research skills or tools."
        let quiet = hasFlag("--quiet")
        image = ComposerPanel(config: .default).renderForSnapshot(
            text: flag("--text") ?? (quiet ? "looks good, ship it" : hasFlag("--long") ? longText : "Does this work properly now"),
            reading: quiet ? good : hasFlag("--long") ? long : short,
            preview: hasFlag("--preview"), app: "Ghostty", usingWindow: hasFlag("--window"))
    } else if hasFlag("--coach") {
        let coach = CoachPanelPresenter()
        coach.model.appName = "Ghostty"
        coach.model.intent = "Add a live prompt coach to Prose"
        coach.model.missing = "Where to read text, the trigger, the UI, the done criteria"
        coach.model.suggestion = "In the Prose app (~/moxordo/prose), add a Live Coach: read the focused text field through Accessibility (not keystrokes), wait for a typing pause, and suggest a stronger prompt in a panel that does not take focus.\n\nDone when: it works in Ghostty's Claude Code prompt box, it never reads password fields, and `swift test` passes."
        coach.model.canReplace = false
        image = coach.renderForSnapshot()
    } else {
        let presenter = PanelPresenter()
        let original = flag("--text") ?? sampleText
        let rewrite = "I think we should consider doing the deploy later tonight, if that works for everyone."
        image = presenter.renderForSnapshot(original: original, rewrite: rewrite, phase: .done)
    }
    guard let image,
          let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        FileHandle.standardError.write(Data("snapshot failed to render\n".utf8))
        return 1
    }
    do {
        try png.write(to: URL(fileURLWithPath: out))
        print("wrote \(out) (\(Int(image.size.width))×\(Int(image.size.height)))")
        return 0
    } catch {
        FileHandle.standardError.write(Data("write failed: \(error)\n".utf8))
        return 1
    }
}
#endif

#if canImport(AppKit)
/// C-compatible CGEventTap callback (can't capture Swift context). Prints any
/// pressure/mouse event the tap sees — 34 == NSEventType.pressure.
private func diagnoseTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    let out: (String) -> Void = { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) }
    if type.rawValue == 34, let ns = NSEvent(cgEvent: event) {
        out("  [CGtap pressure] stage=\(ns.stage) pressure=\(String(format: "%.2f", ns.pressure))")
    } else if type == .leftMouseDown {
        out("  [CGtap leftMouseDown]")
    }
    return Unmanaged.passUnretained(event)
}

@MainActor
func runDiagnose() -> Never {
    func dout(_ s: String) { FileHandle.standardOutput.write(Data((s + "\n").utf8)) }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let config = resolveConfig()
    dout("── prose diagnose ──")
    dout("accessibility trusted : \(Permissions.isAccessibilityTrusted)")
    dout("endpoint / model      : \(config.normalizedBaseURL)  \(config.model)  key=\((config.apiKey?.isEmpty == false) ? "set" : "none")")
    dout("SF symbol resolves    : \(NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: nil) != nil)")

    // 1) Force-click via NSEvent global .pressure monitor
    let fc = ForceClickTrigger()
    fc.start { dout("✅ ForceClickTrigger FIRED (NSEvent stage-2 detected)") }
    dout("NSEvent .pressure monitor installed : \(fc.globalMonitorInstalled)")

    // 2) Raw NSEvent global monitors (see what actually arrives)
    let rawPressure = NSEvent.addGlobalMonitorForEvents(matching: [.pressure]) { ev in
        dout("  [NSEvent pressure] stage=\(ev.stage) pressure=\(String(format: "%.2f", ev.pressure))")
    }
    let rawMouse = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { ev in
        dout("  [NSEvent leftMouseDown] stage=\(ev.stage)")
    }
    dout("raw NSEvent monitors  : pressure=\(rawPressure != nil ? "ok" : "NIL") mouse=\(rawMouse != nil ? "ok" : "NIL")")

    // 3) CGEventTap for pressure (bit 34) + mouse — the more reliable low-level path
    let mask: CGEventMask = (1 << 34) | (1 << CGEventType.leftMouseDown.rawValue)
    let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
        eventsOfInterest: mask, callback: diagnoseTapCallback, userInfo: nil
    )
    if let tap {
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        dout("CGEventTap (pressure) : installed")
    } else {
        dout("CGEventTap (pressure) : FAILED (needs Accessibility)")
    }

    // 4) Capture test on whatever is currently selected
    Task { @MainActor in
        let cap = CompositeCapture([AXSelectionCapture(), ClipboardCopyCapture()])
        let text = await cap.capturedSelection()
        dout("capture test          : \(text.map { "\"\($0.prefix(60))\"" } ?? "nil (nothing selected or no Accessibility)")")
    }

    let seconds = Double(flag("--seconds") ?? "20") ?? 20
    dout("\n→ Switch to another app, SELECT some text, then FORCE-CLICK it.")
    dout("  Watching for \(Int(seconds))s — lines above will show what each mechanism receives.\n")
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        dout("── diagnose done ──")
        exit(0)
    }
    app.run()
    fatalError("unreachable")
}
#endif

// MARK: - Dispatch

switch command {
case "help", "-h", "--help":
    printUsage()

case "version", "--version":
    print("prose \(ProseVersion.current)")

case "config":
    await runConfig()

case "export":
    exit(runExport())

case "import":
    let code = await runImport()
    exit(code)

case "diagnose":
    #if canImport(AppKit)
    runDiagnose()
    #else
    print("unsupported platform"); exit(2)
    #endif

case "selftest":
    let code = await runSelftest()
    exit(code)

case "coach-test":
    let code = await runCoachTest()
    exit(code)

case "coach-probe":
    #if canImport(AppKit)
    exit(runCoachProbe())
    #else
    print("unsupported platform"); exit(2)
    #endif

case "capture-test":
    #if canImport(AppKit)
    let code = await runCaptureTest()
    exit(code)
    #else
    print("unsupported platform"); exit(2)
    #endif

case "login-item":
    #if canImport(AppKit)
    if arguments.count > 1 {
        do { try LoginItem.set(arguments[1] == "on") } catch {
            FileHandle.standardError.write(Data("login-item: \(error.localizedDescription)\n".utf8)); exit(1)
        }
    }
    print("login-item: \(LoginItem.isOn ? "on" : "off")")
    #endif

case "snapshot":
    #if canImport(AppKit)
    let code = runSnapshot()
    exit(code)
    #else
    print("unsupported platform"); exit(2)
    #endif

case "run":
    #if canImport(AppKit)
    MenuBarApp.launch(config: ConfigLoader.load())
    #else
    print("GUI requires macOS"); exit(2)
    #endif

default:
    FileHandle.standardError.write(Data("unknown command: \(command)\n".utf8))
    printUsage()
    exit(2)
}
