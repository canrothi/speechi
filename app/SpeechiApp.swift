import AppKit

// ─── Configuration ──────────────────────────────────────────────────────

let CONFIG_DIR = NSString("~/.speechi").expandingTildeInPath
let CONFIG_FILE = (CONFIG_DIR as NSString).appendingPathComponent("config.json")
let JOBS_DIR = (CONFIG_DIR as NSString).appendingPathComponent("jobs")

let WHISPER_LARGE_V3 = "openai/whisper-large-v3"
let WHISPER_TURBO = "csukuangfj/sherpa-onnx-whisper-turbo"
let WHISPER_SMALL = "csukuangfj/sherpa-onnx-whisper-small"
let WHISPER_TINY = "csukuangfj/sherpa-onnx-whisper-tiny"
/// Inside the app, unless it was built without cargo (build.sh).
let TINYASR = "TelegramMessenger/TinyASR"
let HAS_TINYASR = Bundle.main.url(forResource: "libspeechi_tinyasr", withExtension: "dylib") != nil

struct SpeechiConfig: Codable, Equatable {
    var asrModel: String
    var asrLanguage: String
    var maxSegmentSeconds: Int
    var jobDeadlineSeconds: Int
    var hotkey: [String]
    var translateLang: String
    var keepRecordings = true  // new installations start with false, see `load`

    static let `default` = SpeechiConfig(
        asrModel: WHISPER_TURBO,
        asrLanguage: "tr",
        maxSegmentSeconds: 20,
        jobDeadlineSeconds: 900,
        hotkey: ["control", "shift"],
        translateLang: "English"
    )

    private enum CodingKeys: String, CodingKey {
        case asrModel, asrLanguage, maxSegmentSeconds, jobDeadlineSeconds
        case hotkey, translateLang, keepRecordings
    }

    init(asrModel: String, asrLanguage: String, maxSegmentSeconds: Int, jobDeadlineSeconds: Int,
         hotkey: [String], translateLang: String) {
        self.asrModel = asrModel
        self.asrLanguage = asrLanguage
        self.maxSegmentSeconds = maxSegmentSeconds
        self.jobDeadlineSeconds = jobDeadlineSeconds
        self.hotkey = hotkey
        self.translateLang = translateLang
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        asrModel = try values.decodeIfPresent(String.self, forKey: .asrModel) ?? Self.default.asrModel
        if ![WHISPER_LARGE_V3, WHISPER_TURBO, WHISPER_SMALL, WHISPER_TINY].contains(asrModel) && !(asrModel == TINYASR && HAS_TINYASR) {
            asrModel = Self.default.asrModel
        }
        asrLanguage = try values.decodeIfPresent(String.self, forKey: .asrLanguage) ?? Self.default.asrLanguage
        if asrLanguage != "auto" && !Self.languageCodes.values.contains(asrLanguage) {
            asrLanguage = Self.default.asrLanguage
        }
        maxSegmentSeconds = try values.decodeIfPresent(Int.self, forKey: .maxSegmentSeconds)
            ?? Self.default.maxSegmentSeconds
        jobDeadlineSeconds = try values.decodeIfPresent(Int.self, forKey: .jobDeadlineSeconds)
            ?? Self.default.jobDeadlineSeconds
        hotkey = try values.decodeIfPresent([String].self, forKey: .hotkey) ?? Self.default.hotkey
        translateLang = try values.decodeIfPresent(String.self, forKey: .translateLang) ?? Self.default.translateLang
        keepRecordings = try values.decodeIfPresent(Bool.self, forKey: .keepRecordings) ?? true  // a config from before this setting
    }

    /// Without what only the app uses: when this changes, the engine must start again.
    var forEngine: SpeechiConfig {
        var config = self
        config.translateLang = Self.default.translateLang
        return config
    }

    static let languageCodes = [
        "English": "en", "Turkish": "tr", "German": "de", "French": "fr",
        "Spanish": "es", "Italian": "it", "Portuguese": "pt", "Dutch": "nl",
        "Russian": "ru", "Arabic": "ar", "Chinese": "zh", "Japanese": "ja",
        "Korean": "ko", "Hindi": "hi", "Polish": "pl", "Swedish": "sv",
        "Czech": "cs", "Greek": "el",
    ]

    static func languageCode(for language: String) -> String {
        languageCodes[language] ?? "en"
    }

    static func load(from file: String = CONFIG_FILE, jobs: String = JOBS_DIR) -> SpeechiConfig {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)),
              let config = try? JSONDecoder().decode(SpeechiConfig.self, from: data)
        else {
            var c = SpeechiConfig.default
            // Only a really new installation does not keep recordings.
            c.keepRecordings = FileManager.default.fileExists(atPath: file) || FileManager.default.fileExists(atPath: jobs)
            c.save(to: file)
            return c
        }
        config.save(to: file)  // Persist legacy configs using the current schema.
        return config
    }

    func save(to file: String = CONFIG_FILE) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(self) else { return }
        try? FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: nil)
        try? data.write(to: URL(fileURLWithPath: file))
    }
}

// ─── Overlay ────────────────────────────────────────────────────────────

class RoundedBG: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).fill(
            using: NSColor(calibratedRed: 0.12, green: 0.12, blue: 0.12, alpha: 0.55))
    }
}

extension NSBezierPath {
    func fill(using color: NSColor) {
        color.setFill()
        fill()
    }
}

class OverlayPanel {
    private var panel: NSPanel?, isNotice = false
    private static let font = NSFont.boldSystemFont(ofSize: 14)

    func show(translate: Bool = false) {
        if isNotice { hide() }
        show(translate ? "\u{1F310} Translating" : "\u{1F3A4} Recording", width: 170)
    }

    /// Long enough to read it, and never instead of the recording sign.
    func notice(_ text: String) {
        if isNotice { hide() }
        guard panel == nil else { return }
        show(text, width: max(400, (text as NSString).size(withAttributes: [.font: Self.font]).width + 40))
        isNotice = true
        let shown = panel
        DispatchQueue.main.asyncAfter(deadline: .now() + max(4, Double(text.count) / 12)) { [weak self] in
            if let self, self.panel === shown { self.hide() }
        }
    }

    private func show(_ text: String, width w: CGFloat) {
        if panel != nil { return }
        guard let screen = NSScreen.main?.frame else { return }
        let h: CGFloat = 30
        let p = NSPanel(
            contentRect: NSRect(x: (screen.width - w) / 2, y: 90, width: w, height: h),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.ignoresMouseEvents = true

        p.contentView?.addSubview(RoundedBG(frame: NSRect(x: 0, y: 0, width: w, height: h)))
        let label = NSTextField(frame: NSRect(x: 0, y: 5, width: w, height: 20))
        label.stringValue = text
        label.isBezeled = false; label.drawsBackground = false
        label.isEditable = false; label.isSelectable = false
        label.textColor = .white
        label.font = Self.font
        label.alignment = .center
        p.contentView?.addSubview(label)
        p.orderFrontRegardless()
        panel = p
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
        isNotice = false
    }
}

// ─── Python Bridge ──────────────────────────────────────────────────────

struct EngineFailure {
    let message: String
    let stage: String
    let jobId: String?
    let recoverable: Bool
}

class PythonBridge: @unchecked Sendable {
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var buffer = Data()
    fileprivate var lastConfig: SpeechiConfig?
    private var generation = 0
    var onReady: (() -> Void)?
    var onResult: ((String) -> Void)?
    var onError: ((EngineFailure) -> Void)?
    var onStatus: ((String, String?) -> Void)?
    var onProgress: ((String, String?, Int?) -> Void)?
    var onRecoveryAvailable: ((String) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onCaptureLive: ((String?) -> Void)?
    var onSpeechModel: ((DownloadState) -> Void)?
    var onModels: (([DownloadedModel]) -> Void)?
    var onCommandState: ((String, String) -> Void)?
    var onCommandText: ((Int, String, Bool) -> Void)?

    /// `isAppStart`: not when only the engine starts again; then it deletes the failed jobs that are not to be kept.
    func start(config: SpeechiConfig, isAppStart: Bool) {
        if process?.isRunning == true { stop() }
        generation += 1
        let launchGeneration = generation
        buffer.removeAll(keepingCapacity: true)
        let proc = Engine.process(isAppStart ? ["--app-start"] : [])
        let sin = Pipe(), sout = Pipe()
        proc.standardInput = sin
        proc.standardOutput = sout
        stdinPipe = sin
        stdoutPipe = sout
        let errPipe = Pipe()
        proc.standardError = errPipe
        errPipe.fileHandleForReading.readabilityHandler = { fh in
            // Only the engine's own notes: what a library or a crash prints may hold a text of the user.
            for line in String(decoding: fh.availableData, as: UTF8.self).split(separator: "\n") where line.hasPrefix("speechi: ") {
                NSLog("Speechi engine: %@", String(line.dropFirst(9)))
            }
        }
        sout.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard !data.isEmpty, let self, self.generation == launchGeneration else { return }
            self.handleOutput(data)
        }

        do {
            try proc.run()
            process = proc
            proc.terminationHandler = { [weak self] p in
                NSLog("Speechi engine exited with code %d", p.terminationStatus)
                guard let self, self.generation == launchGeneration else { return }
                DispatchQueue.main.async {
                    guard self.generation == launchGeneration else { return }
                    self.process = nil
                    self.onExit?(p.terminationStatus)
                }
            }
            // Send config as first line
            let data = try JSONEncoder().encode(config)
            lastConfig = config
            write(String(data: data, encoding: .utf8)!)
        } catch {
            onError?(EngineFailure(message: "Failed to start engine: \(error)",
                                   stage: "startup", jobId: nil, recoverable: false))
        }
    }

    private func handleOutput(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            else { continue }
            DispatchQueue.main.async { [self] in
                let event = json["event"] as? String
                if event == "status" || (event == nil && json["status"] != nil),
                   let s = json["status"] as? String {
                    NSLog("Speechi engine status: %@", s)
                    if s == "ready" { self.onReady?() }
                    self.onStatus?(s, json["jobId"] as? String)
                }
                if event == "model_progress", let done = json["done"] as? Int, let total = json["total"] as? Int {
                    self.onSpeechModel?(.running(done: done, total: total))
                }
                // At once: until the first progress it can take seconds, in which Speechi would look ready.
                if event == "model", json["state"] as? String == "downloading", let total = json["total"] as? Int {
                    self.onSpeechModel?(.running(done: 0, total: total))
                }
                if event == "model", json["state"] as? String == "failed" {
                    self.onSpeechModel?(.failed(json["error"] as? String ?? "The download failed"))
                }
                if event == "models", let models = json["models"] as? [[String: Any]] { self.onModels?(models.compactMap(DownloadedModel.init)) }
                if event == "capture_live" { self.onCaptureLive?(json["jobId"] as? String) }
                if event == "segment" {
                    self.onProgress?(json["stage"] as? String ?? "segment",
                                     json["jobId"] as? String, nil)
                }
                if event == "queue" {
                    self.onProgress?("queue", json["jobId"] as? String,
                                     json["pending"] as? Int)
                }
                if event == "recovery_available", let jobId = json["jobId"] as? String {
                    self.onRecoveryAvailable?(jobId)
                }
                if event == "command_state", let state = json["state"] as? String {
                    self.onCommandState?(state, json["reason"] as? String ?? "")
                }
                if event == "command_partial" || event == "command_final",
                   let id = json["utteranceId"] as? Int, let text = json["text"] as? String {
                    self.onCommandText?(id, text, event == "command_final")
                }
                if event == "result" || (event == nil && json["result"] != nil),
                   let r = json["result"] as? String {
                    NSLog("Speechi engine result: %d chars", r.count)
                    onResult?(r)
                }
                if event == "error" || (event == nil && json["error"] != nil),
                   let e = json["error"] as? String {
                    NSLog("Speechi engine error: %@, %@", json["code"] as? String ?? "?", json["stage"] as? String ?? "?")  // not its message: it may hold a text
                    onError?(EngineFailure(
                        message: e,
                        stage: json["stage"] as? String ?? "engine",
                        jobId: json["jobId"] as? String,
                        recoverable: json["recoverable"] as? Bool ?? false))
                }
            }
        }
    }

    private func write(_ s: String) {
        stdinPipe?.fileHandleForWriting.write((s + "\n").data(using: .utf8)!)
    }

    func send(_ cmd: String) { send(["cmd": cmd]) }

    func delete(model file: String) { send(["cmd": "delete_model", "file": file]) }

    func retry(jobId: String?) {
        var message: [String: Any] = ["cmd": "retry"]
        if let jobId { message["jobId"] = jobId }
        send(message)
    }

    private func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let line = String(data: data, encoding: .utf8) else { return }
        write(line)
    }

    func stop() {
        generation += 1
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        let proc = process
        let sin = stdinPipe
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        buffer.removeAll(keepingCapacity: false)
        sin?.fileHandleForWriting.closeFile()
        proc?.terminate()
        proc?.waitUntilExit()
    }

    var isRunning: Bool { process?.isRunning ?? false }
}

// ─── Shortcuts ──────────────────────────────────────────────────────────

/// Two modifier keys each: a letter would also be typed into the app in front, and three keys would pass through another pair.
enum Shortcut: String, CaseIterable {
    case transcribe, translate, command

    static let off = "Off"
    static let pairs: [(name: String, keys: NSEvent.ModifierFlags)] = [
        ("Ctrl+Shift", [.control, .shift]), ("Opt+Shift", [.option, .shift]), ("Ctrl+Opt", [.control, .option]),
        ("Ctrl+Cmd", [.control, .command]), ("Opt+Cmd", [.option, .command]), ("Shift+Cmd", [.shift, .command]),
        // Many keyboards that are not from Apple never tell the Mac about Fn. Alone it would start with every Fn+arrow or Fn+Delete.
        ("Fn+Ctrl", [.function, .control]), ("Fn+Opt", [.function, .option]), ("Fn+Shift", [.function, .shift]), ("Fn+Cmd", [.function, .command]),
    ]
    private var standard: String { Self.pairs[Self.allCases.firstIndex(of: self)!].name }
    private var key: String { "shortcut.\(rawValue)" }

    var name: String {
        get {
            let saved = UserDefaults.standard.string(forKey: key) ?? ""
            return saved == Self.off || Self.pairs.contains { $0.name == saved } ? saved : standard
        }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: key) }
    }
    /// nil = switched off.
    var keys: NSEvent.ModifierFlags? { Self.pairs.first { $0.name == name }?.keys }
    var use: String { ["hold to transcribe", "hold to translate", "tap: command mode"][Self.allCases.firstIndex(of: self)!] }
}

// ─── Settings Window ────────────────────────────────────────────────────

@MainActor
class SettingsController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var asrModelPopup: NSPopUpButton!
    private var asrLanguagePopup: NSPopUpButton!
    private var langPopup: NSPopUpButton!
    private let modelLists = ModelLists()
    private var translationPicker: ModelPicker!, commandPicker: ModelPicker!
    private var translationNote: NSTextField!
    private var commandNeverAsksBox: NSButton!
    private var keepRecordingsBox: NSButton!
    private var shortcutPopups: [NSPopUpButton] = [], shownShortcuts: [String] = []  // in the order of `Shortcut.allCases`
    /// From the top down; `y` is the place of a view in its row. A row whose views are all hidden takes no room.
    private var rows: [(height: CGFloat, views: [(view: NSView, y: CGFloat)])] = []
    private var config: SpeechiConfig

    nonisolated static let speechModels: [(title: String, repo: String)] = [
        ("Whisper turbo (fast, accurate, ~0.9 GB)", WHISPER_TURBO),
        ("Whisper large-v3 (full, slower, ~3.1 GB)", WHISPER_LARGE_V3),
        ("Whisper small (faster, less accurate, ~260 MB)", WHISPER_SMALL),
        ("Whisper tiny (fastest, least accurate, ~45 MB)", WHISPER_TINY),
    ] + (HAS_TINYASR ? [("TinyASR (small and quick, ~35 MB per language)", TINYASR)] : [])
    static let translationLanguages = [
        "English", "Turkish", "German", "French", "Spanish", "Italian",
        "Portuguese", "Dutch", "Russian", "Arabic", "Chinese", "Japanese",
        "Korean", "Hindi", "Polish", "Swedish", "Czech", "Greek",
    ]
    static func commandModel() -> CommandModel { CLIModel.of(ModelUse.command.saved.provider, name: ModelUse.command.saved.model, effort: ModelUse.command.saved.effort) }
    static func translationModel(into language: String) -> CLIModel {
        let (provider, model, effort) = ModelUse.translation.saved
        return CLIModel.of(provider, name: model, effort: effort, system: Translation.prompt(into: language))
    }
    /// One of the two players of a game: a fast one, with another provider the chosen model at its lowest effort.
    static func commandPlayer() -> CommandModel {
        let (provider, model, _) = ModelUse.command.saved
        if provider == .claude { return CLIModel.of(.claude, name: "haiku", effort: "low", system: GamePlay.prompt) }
        let efforts = ModelCatalog.saved(provider).first { $0.id == model }?.efforts ?? ["low"]
        return CLIModel.of(provider, name: model, effort: efforts.first ?? "", system: GamePlay.prompt)
    }
    private static let commandNeverAsksKey = "commandNeverAsks"
    static var commandNeverAsks: Bool { UserDefaults.standard.bool(forKey: commandNeverAsksKey) }
    var onSave: ((SpeechiConfig) -> Void)?

    init(config: SpeechiConfig) { self.config = config; super.init() }

    func show() {
        FrontApp.remember()
        if window == nil { window = makeWindow() }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        modelLists.refresh { [weak self] in
            self?.translationPicker.refresh($0)
            self?.commandPicker.refresh($0)
        }
    }

    func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 100),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Speechi Settings"
        w.delegate = self
        w.isReleasedWhenClosed = false

        /// Each view with its left edge, width, height and place in the row.
        func row(_ height: CGFloat, _ views: [(NSView, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat)]) {
            for (view, x, y, width, height) in views {
                view.frame = NSRect(x: x, y: y, width: width, height: height)
                w.contentView!.addSubview(view)
            }
            rows.append((height, views.map { ($0.0, $0.y) }))
        }
        /// A name and one or two popups.
        func row(_ name: String, _ popups: [(NSPopUpButton, width: CGFloat)]) {
            var x: CGFloat = 165
            row(40, [(NSTextField(labelWithString: name), 20, 10, 140, 20)] + popups.map { popup, width in
                defer { x += width + 10 }
                return (popup, x, 7, width, 26)
            })
        }
        func small(_ label: NSTextField) -> NSTextField {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            return label
        }

        // Speech
        asrModelPopup = NSPopUpButton()
        for model in Self.speechModels {
            asrModelPopup.addItem(withTitle: model.title)
            asrModelPopup.lastItem?.representedObject = model.repo
        }
        asrModelPopup.selectItem(at: Self.speechModels.firstIndex { $0.repo == config.asrModel } ?? 0)
        asrModelPopup.toolTip = "Size of the download; memory use is about the same or a little more."
        row("Speech model:", [(asrModelPopup, 375)])
        asrLanguagePopup = NSPopUpButton()
        for lang in Self.translationLanguages {
            asrLanguagePopup.addItem(withTitle: lang)
            asrLanguagePopup.lastItem?.representedObject = SpeechiConfig.languageCode(for: lang)
        }
        asrLanguagePopup.addItem(withTitle: "Auto (unreliable, only Whisper)")
        asrLanguagePopup.lastItem?.representedObject = "auto"
        asrLanguagePopup.autoenablesItems = false
        asrLanguagePopup.selectItem(at: asrLanguagePopup.itemArray.firstIndex { ($0.representedObject as? String) == config.asrLanguage } ?? 1)
        row("Speech language:", [(asrLanguagePopup, 200)])
        asrModelPopup.target = self
        asrModelPopup.action = #selector(speechModelChanged)
        speechModelChanged()

        // Translation and command mode; their models are not in config.json, which belongs to the engine too
        langPopup = NSPopUpButton()
        for lang in Self.translationLanguages { langPopup.addItem(withTitle: lang) }
        if let i = Self.translationLanguages.firstIndex(of: config.translateLang) { langPopup.selectItem(at: i) }
        row("Translate to:", [(langPopup, 200)])
        translationPicker = ModelPicker(.translation, modelLists) { [weak self] in self?.layOut() }
        commandPicker = ModelPicker(.command, modelLists) { [weak self] in self?.layOut() }
        translationNote = small(NSTextField(labelWithString: ""))
        row("Translate with:", [(translationPicker.providerPopup, 375)])
        row("Model:", [(translationPicker.modelPopup, 200), (translationPicker.effortPopup, 165)])
        row(22, [(translationNote, 20, 4, 520, 16)])
        row(36, [(translationPicker.warning, 20, 3, 520, 30)])
        row("Command mode:", [(commandPicker.providerPopup, 375)])
        row("Model:", [(commandPicker.modelPopup, 200), (commandPicker.effortPopup, 165)])
        row(36, [(commandPicker.warning, 20, 3, 520, 30)])
        commandNeverAsksBox = NSButton(checkboxWithTitle: "Never ask: also sends, deletes and buys on its own", target: nil, action: nil)
        commandNeverAsksBox.state = Self.commandNeverAsks ? .on : .off
        row(30, [(commandNeverAsksBox, 165, 5, 375, 20)])

        // Shortcuts
        var shortcuts: [(NSView, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat)] = [(NSTextField(labelWithString: "Shortcuts:"), 20, 31, 140, 20)]
        for (i, shortcut) in Shortcut.allCases.enumerated() {
            let popup = NSPopUpButton(), use = small(NSTextField(labelWithString: shortcut.use))
            popup.addItems(withTitles: Shortcut.pairs.map(\.name) + [Shortcut.off])
            popup.selectItem(withTitle: shortcut.name)
            popup.target = self; popup.action = #selector(shortcutChanged)
            use.alignment = .center
            shortcutPopups.append(popup)
            shortcuts += [(popup, 165 + 127 * CGFloat(i), 28, 121, 26), (use, 165 + 127 * CGFloat(i), 10, 121, 16)]
        }
        shownShortcuts = shortcutPopups.map { $0.titleOfSelectedItem ?? Shortcut.off }
        row(62, shortcuts)

        // Recordings, Save
        keepRecordingsBox = NSButton(checkboxWithTitle: "Keep dictation recordings and texts", target: nil, action: nil)
        keepRecordingsBox.toolTip = "On: recordings and texts stay in ~/.speechi (jobs and logs). Off: a new recording is deleted as soon as its text is there, or after a day when it failed, and the logs get no texts. What is already kept stays. Translations are never kept."
        keepRecordingsBox.state = config.keepRecordings ? .on : .off
        let button = NSButton(title: "Save", target: self, action: #selector(save))
        button.bezelStyle = .rounded
        row(56, [(keepRecordingsBox, 20, 22, 400, 20), (button, 450, 16, 90, 32)])

        layOut(w)
        w.center()
        return w
    }

    /// The upper edge of the window stays where it is.
    private func layOut(_ made: NSWindow? = nil) {
        guard let window = made ?? window, let content = window.contentView else { return }
        translationNote.stringValue = "The text of a translation goes to \(translationPicker.provider.title), through your own account. The sound stays on this Mac."
        let shown = rows.filter { $0.views.contains { !$0.view.isHidden } }, height = 12 + shown.reduce(0) { $0 + $1.height }, change = height - content.frame.height
        window.setFrame(NSRect(x: window.frame.minX, y: window.frame.minY - change, width: window.frame.width, height: window.frame.height + change), display: true)
        var bottom = height - 12
        for row in shown {
            bottom -= row.height
            for (view, y) in row.views { view.frame.origin.y = bottom + y }
        }
    }

    /// No pair for two uses: the other one takes over the pair that this one had.
    @objc private func shortcutChanged(_ sender: NSPopUpButton) {
        guard let i = shortcutPopups.firstIndex(of: sender) else { return }
        let name = sender.titleOfSelectedItem
        if name != Shortcut.off { shortcutPopups.first { $0 !== sender && $0.titleOfSelectedItem == name }?.selectItem(withTitle: shownShortcuts[i]) }
        shownShortcuts = shortcutPopups.map { $0.titleOfSelectedItem ?? Shortcut.off }
    }

    /// TinyASR has to be told the language.
    @objc private func speechModelChanged() {
        let isTiny = asrModelPopup.selectedItem?.representedObject as? String == TINYASR
        asrLanguagePopup.lastItem?.isEnabled = !isTiny
        if isTiny && asrLanguagePopup.selectedItem === asrLanguagePopup.lastItem { asrLanguagePopup.selectItem(withTitle: "Turkish") }
    }

    @objc private func save() {
        config.asrModel = asrModelPopup.selectedItem?.representedObject as? String ?? SpeechiConfig.default.asrModel
        config.asrLanguage = asrLanguagePopup.selectedItem?.representedObject as? String
            ?? SpeechiConfig.default.asrLanguage
        config.translateLang = langPopup.selectedItem?.title ?? "English"
        config.keepRecordings = keepRecordingsBox.state == .on
        config.save()
        translationPicker.save()
        commandPicker.save()
        UserDefaults.standard.set(commandNeverAsksBox.state == .on, forKey: Self.commandNeverAsksKey)
        for (shortcut, name) in zip(Shortcut.allCases, shownShortcuts) { shortcut.name = name }
        close()
        onSave?(config)
    }

    private func close() {
        window?.orderOut(nil)  // hide, don't close (avoids animation dealloc crash)
        FrontApp.goBack()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        close()
        return false
    }
}

// ─── App Delegate ───────────────────────────────────────────────────────

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var statusLabel: NSMenuItem!
    private var retryItem: NSMenuItem!
    private let overlay = OverlayPanel()
    private let bridge = PythonBridge()
    private var settings: SettingsController?
    private let permissions = PermissionsController(), downloads = DownloadsController()
    private var monitors: [Any] = []
    private let translator = Translator()
    private var isAsking = false  // whether texts may go to the provider of the translation
    private var config = SpeechiConfig.load()
    private var isRecording = false
    private var isTranslateMode = false  // the text of this recording, or of this retry, is to be translated
    private var isReady = false
    private var isAppStart = true  // until the engine was ready once
    private var retryJobId: String?, retryTranslates = false
    private var targetAppPID: pid_t?
    private let commandPanel = CommandPanel()
    private let commandEyes = AccessibilityEyes()
    private let commandHands = SystemHands()
    private lazy var commandRunner: CommandRunner = {
        let runner = CommandRunner(eyes: commandEyes, hands: commandHands, model: SettingsController.commandModel(), ui: commandPanel)
        let keepsTexts = { [weak self] in self?.config.keepRecordings == true }
        (runner.logsTexts, commandHands.keepsTexts) = (keepsTexts, keepsTexts)
        runner.newModel = SettingsController.commandModel
        runner.log = { [weak self] in self?.log($0) }
        runner.asks = { !SettingsController.commandNeverAsks }
        runner.newGame = { [commandHands] in GamePlay(hands: commandHands, asks: !SettingsController.commandNeverAsks, players: $0, player: SettingsController.commandPlayer) }
        return runner
    }()
    private var commandChord = CommandChord()
    private var recordingKeys: NSEvent.ModifierFlags = []
    private var isCommandOn = false
    private var commandTouch: Timer?
    private var isDictating = false  // from the engine's "recording" until the result or an error
    private var shownUtterance: Int?
    private var idleIcon: NSImage?

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMenubar()
        setupHotkey()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.prepareFrontApp() }
        }
        setupDownloads()
        DispatchQueue.global(qos: .utility).async { PrivateFolder.deleteLeftovers() }
        Task { await CLI.readLoginPath() }  // to find the command line programs of the models
        if Permission.isNeededOneMissing { permissions.show() }
        if !Permission.accessibility.isGiven {
            // Monitors from before the permission may stay deaf.
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
                guard AXIsProcessTrusted() else { return }
                timer.invalidate()
                MainActor.assumeIsolated { self?.setupHotkey() }
            }
        }
        startEngine()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // — Menubar —

    private func setupMenubar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let iconPath = Bundle.main.path(forResource: "menubar_icon_dark", ofType: "png")
            ?? ((ProcessInfo.processInfo.arguments[0] as NSString).deletingLastPathComponent as NSString).appendingPathComponent("menubar_icon_dark.png")
        if let img = NSImage(contentsOfFile: iconPath) {
            img.isTemplate = true
            img.size = NSSize(width: 18, height: 18)
            statusItem.button?.image = img
        } else {
            statusItem.button?.title = "\u{1F3A4}"
        }

        let menu = NSMenu()
        statusLabel = NSMenuItem(title: "Starting...", action: nil, keyEquivalent: "")
        menu.addItem(statusLabel)
        retryItem = NSMenuItem(title: "Retry Last Job", action: #selector(retryLastJob), keyEquivalent: "r")
        retryItem.target = self
        retryItem.isEnabled = false
        menu.addItem(retryItem)
        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.allowsAutomaticKeyEquivalentLocalization = false  // macOS makes Cmd+Ö of it on a Turkish keyboard
        menu.addItem(settingsItem)
        menu.addItem(NSMenuItem(title: "Permissions...", action: #selector(openPermissions), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Downloads...", action: #selector(openDownloads), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Speechi", action: #selector(quit), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private func setStatus(_ text: String) {
        DispatchQueue.main.async { self.statusLabel.title = text }
    }

    /// Times and states of the models, in command.log.
    private func log(_ text: String) {
        let app = config.keepRecordings ? " \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "no app")" : ""
        let path = (CONFIG_DIR as NSString).appendingPathComponent("command.log"), line = "\(Date().formatted(.iso8601))\(app): \(text)\n"
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let file = FileHandle(forWritingAtPath: path) else { return }
        file.seekToEndOfFile()
        file.write(Data(line.utf8))
    }

    // — Hotkey —

    private func setupHotkey() {
        monitors.forEach(NSEvent.removeMonitor)
        commandChord.keys = Shortcut.command.keys
        let listen: (NSEvent) -> Void = { [weak self] event in
            guard let self else { return }
            let current = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if self.commandChord.modifiersChanged(current, at: event.timestamp) { self.toggleCommandMode() }

            if !self.isRecording {
                guard self.isReady, !self.translator.isBusy else { return }
                let held = current.intersection([.control, .option, .shift, .command, .function])
                if held == Shortcut.translate.keys {
                    if self.mayTranslate(held) { self.startRecording(held, translates: true) }
                }
                else if held == Shortcut.transcribe.keys { self.startRecording(held, translates: false) }
            } else {
                // Stop when any combo key is released
                if !current.isSuperset(of: self.recordingKeys) {
                    self.isRecording = false
                    self.overlay.hide()
                    self.bridge.send("stop")
                    self.isReady = false
                    self.setStatus("Transcribing...")
                }
            }
        }
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: listen),
            // The global monitor hears nothing while Speechi itself is the active app.
            NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { listen($0); return $0 },
            NSEvent.addGlobalMonitorForEvents(
                matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
                self?.commandChord.otherInput()
            },
        ].compactMap { $0 }
    }

    private func startRecording(_ keys: NSEvent.ModifierFlags, translates: Bool) {
        recordingKeys = keys
        clearRetry()
        targetAppPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        isRecording = true
        isTranslateMode = translates
        bridge.send("start")
        if translates { prepareTranslator() }  // so that it is ready when the speech ends
    }

    // — Translation —

    private func prepareTranslator() { translator.prepare(SettingsController.translationModel(into: config.translateLang)) }

    /// Nothing is recorded for a translation that cannot be made, or that the user has not agreed to.
    private func mayTranslate(_ keys: NSEvent.ModifierFlags) -> Bool {
        let provider = ModelUse.translation.saved.provider, isMissing = CLI.isMissing(provider)
        if !isMissing, Translation.isAllowed(provider) { return true }
        // The same keys begin many shortcuts of other apps (Opt+Shift+arrow): say something only when they are held alone.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            let held = NSEvent.modifierFlags.intersection([.control, .option, .shift, .command, .function])
            let isAlone = [CGEventType.keyDown, .leftMouseDown].allSatisfy { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) > 0.6 }
            guard let self, held == keys, isAlone else { return }
            if isMissing { self.overlay.notice(ModelFailure(provider, .missing).message) } else { self.askToTranslate() }
        }
        return false
    }

    /// Once per provider: no text goes to it without a yes.
    private func askToTranslate(then: @escaping () -> Void = {}) {
        guard !isAsking else { return }
        isAsking = true
        // From the run loop and not from the main queue: an open question must not hold back what the engine sends.
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { self.showTranslationQuestion(then) } }
    }

    private func showTranslationQuestion(_ then: () -> Void) {
        defer { isAsking = false }
        FrontApp.remember()
        let alert = NSAlert(), provider = ModelUse.translation.saved.provider
        alert.messageText = "Translate with \(provider.title)?"
        alert.informativeText = "The text of what you say goes to \(provider.title), through your own account. The sound stays on this Mac. You can choose another provider in Settings."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        let isYes = alert.runModal() == .alertFirstButtonReturn
        alert.window.orderOut(nil)
        FrontApp.goBack()
        guard isYes else { return }
        Translation.allow(provider)
        then()
    }

    /// The transcript is there. When its translation fails it goes to the clipboard, and stays in memory for a retry.
    private func translate(_ text: String) {
        setStatus("Translating...")
        let start = Date(), target = targetAppPID, model = ModelUse.translation.saved
        targetAppPID = nil
        translator.translate(text, with: SettingsController.translationModel(into: config.translateLang)) { [weak self] result in
            guard let self else { return }
            var end = "done"
            switch result {
            case .success(let translation): deliver(translation, to: target)
            case .failure(let failure):
                end = failure.kind.rawValue
                NSPasteboard.general.put(text, isPrivate: !config.keepRecordings)
                retryItem.isEnabled = true
                overlay.notice("\(failure.message). The original text is on the clipboard.")
                setStatus("Not translated: \(failure.message)")
            }
            log("[\(model.provider.rawValue) \(model.model)/\(model.effort)] translation: \(end), \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        }
    }

    // — Downloads —

    private func setupDownloads() {
        (permissions.neighbour, downloads.neighbour) = (downloads, permissions)
        downloads.onRetrySpeech = { [weak self] in
            guard let self else { return }
            if self.bridge.isRunning { self.bridge.send("download_model") } else { self.startEngine() }
        }
        downloads.onListModels = { [weak self] in if let self, self.bridge.isRunning { self.bridge.send("models") } }
        downloads.onDeleteModel = { [weak self] in if let self, self.bridge.isRunning { self.bridge.delete(model: $0) } }
        bridge.onModels = { [weak self] in self?.downloads.models = $0 }
        bridge.onSpeechModel = { [weak self] state in
            guard let self else { return }
            let isNews = self.downloads.speechState.percent == nil  // one time per download, not after the user closed the window
            self.downloads.speechState = state
            self.isReady = false
            if let percent = state.percent { self.setStatus("Downloading speech model: \(percent)%") } else { self.setStatus("Speech model missing: see Downloads") }
            if isNews || state.percent == nil, !self.downloads.isVisible { self.downloads.show() }
        }
    }

    // — Voice command mode —

    private func toggleCommandMode() {
        guard bridge.isRunning else { return }
        if isCommandOn { turnOffCommandMode(); return }
        switch downloads.speechState {
        case .running, .failed: return downloads.show()  // nothing could be understood yet
        default: break
        }
        isCommandOn = true
        shownUtterance = nil
        idleIcon = statusItem.button?.image
        let icon = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Voice command mode on")
        icon?.isTemplate = true
        statusItem.button?.image = icon
        commandPanel.show("Starting…")
        bridge.send("command_start")
        // A long task runs without speech; the engine would turn the mode off.
        commandTouch = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self, self.commandRunner.isBusy { self.bridge.send("command_touch") } }
        }
    }

    private func turnOffCommandMode() {
        guard isCommandOn else { return }
        if bridge.isRunning { bridge.send("command_stop") }
        commandModeEnded()
        commandPanel.hide()
    }

    /// Every way out of the mode comes through here.
    private func commandModeEnded() {
        isCommandOn = false
        commandTouch?.invalidate()
        statusItem.button?.image = idleIcon
        commandRunner.stop()
        commandEyes.release()
    }

    private func showListening() {
        guard isCommandOn else { return }
        shownUtterance = nil
        commandPanel.notice(isDictating ? "Dictating…" : "")
    }

    /// Web content takes about 2 s to become readable: start early.
    private func prepareFrontApp() {
        guard isCommandOn, let front = NSWorkspace.shared.frontmostApplication, front != .current else { return }
        commandEyes.prepare(front)
    }

    /// Once; without the permission the mode works from the texts and controls alone.
    private func askForScreenRecording() {
        let asked = Permission.askedForScreenRecording
        guard !CGPreflightScreenCaptureAccess(), !UserDefaults.standard.bool(forKey: asked) else { return }
        UserDefaults.standard.set(true, forKey: asked)
        CGRequestScreenCaptureAccess()
    }

    private func setDictating(_ active: Bool) {
        guard isDictating != active else { return }
        isDictating = active
        if active, isCommandOn { commandRunner.interrupt() }  // dictation has priority
        showListening()
    }

    private func commandStateChanged(_ state: String, _ reason: String) {
        if state == "on" {
            // Never leave the microphone open without a panel.
            guard isCommandOn else { bridge.send("command_stop"); return }
            showListening()
            commandRunner.start()
            prepareFrontApp()
            askForScreenRecording()
            return
        }
        // "user" answers our own command_stop; the panel is already hidden, or is on again after a quick second press.
        guard isCommandOn, reason != "user" else { return }
        commandModeEnded()
        let messages = [
            "idle": "Voice command mode off: no speech for 2 minutes",
            "audio_stalled": "Voice command mode off: the microphone stopped",
            "mic_failed": "Voice command mode off: the microphone could not be opened",
            "decode_failed": "Voice command mode off: transcription failed",
        ]
        commandPanel.close(with: messages[reason] ?? "Voice command mode off")
    }

    private func commandTextChanged(_ utterance: Int, _ text: String, _ isFinal: Bool) {
        guard isCommandOn else { bridge.send("command_stop"); return }
        guard !isDictating else { return }
        if !text.isEmpty {
            shownUtterance = utterance
            commandPanel.live(text, dimmed: !isFinal)
        } else if shownUtterance == utterance { commandPanel.showStatus() }
        // Empty ones too: the runner resumes a request that was interrupted by nothing.
        if isFinal { commandRunner.heard(final: text) } else { commandRunner.heard(partial: text) }
    }

    // — Engine —

    private func startEngine() {
        isReady = false
        downloads.speechState = .unknown  // so that a download for another model opens the window Downloads again
        setStatus("Loading model...")

        bridge.onReady = { [weak self] in
            guard let self else { return }
            (self.isReady, self.isAppStart) = (true, false)
            self.downloads.speechName = SettingsController.speechModels.first { $0.repo == self.config.asrModel }?.title.components(separatedBy: " (")[0] ?? ""
            self.downloads.speechState = .ready
            self.setStatus("Ready")
        }
        bridge.onStatus = { [weak self] status, _ in
            guard let self else { return }
            if status == "recording" || status == "retrying" { self.setDictating(true) }
            if status == "cancelled" { self.setDictating(false) }
            switch status {
            case "recording": self.setStatus(self.isTranslateMode ? "Recording for translation..." : "Recording...")
            case "processing":
                self.isReady = false
                self.setStatus("Transcribing...")
            case "retrying":
                self.isReady = false
                self.setStatus("Retrying...")
            case "cancelled":
                self.translator.stopWaiting()
                self.isTranslateMode = false
                self.isReady = true
                self.setStatus("Ready")
            default: break
            }
        }
        // The overlay says "speak now", so it waits for the microphone; a key released before that shows nothing.
        bridge.onCaptureLive = { [weak self] _ in
            guard let self, self.isRecording else { return }
            self.overlay.show(translate: self.isTranslateMode)
        }
        bridge.onProgress = { [weak self] stage, _, pending in
            guard let self else { return }
            switch stage {
            case "captured": self.setStatus("Audio segment saved...")
            case "transcribed": self.setStatus("Finishing transcript...")
            case "queue" where pending == 0: break  // comes after the result
            case "queue": self.setStatus("Processing \(pending ?? 0) segment(s)...")
            default: self.setStatus("Processing...")
            }
        }
        bridge.onRecoveryAvailable = { [weak self] jobId in
            guard let self else { return }
            self.retryJobId = jobId
            self.retryItem.isEnabled = true
            self.setStatus("Recovery available")
        }
        bridge.onResult = { [weak self] text in
            guard let self else { return }
            self.setDictating(false)
            self.clearRetry()
            self.isReady = true
            let translates = self.isTranslateMode && !text.isEmpty
            self.isTranslateMode = false
            if translates { return self.translate(text) }
            self.translator.stopWaiting()
            let target = self.targetAppPID
            self.targetAppPID = nil
            if text.isEmpty { self.setStatus("Ready") } else { self.deliver(text, to: target) }
        }
        bridge.onError = { [weak self] failure in
            guard let self else { return }
            self.setDictating(false)
            if failure.stage == "startup" { self.turnOffCommandMode() }
            self.isRecording = false
            let translates = self.isTranslateMode
            self.isTranslateMode = false
            self.translator.stopWaiting()
            self.isReady = self.bridge.isRunning && failure.stage != "startup"
            self.overlay.hide()
            if failure.recoverable || failure.stage == "startup" {
                (self.retryJobId, self.retryTranslates) = (failure.jobId, translates)
                self.retryItem.isEnabled = true
            }
            self.setStatus("Error [\(failure.stage)]: \(failure.message.prefix(55))")
        }
        bridge.onExit = { [weak self] code in
            guard let self else { return }
            self.turnOffCommandMode()
            self.isDictating = false
            self.isReady = false
            self.isRecording = false
            if self.isTranslateMode { self.retryTranslates = true }
            self.isTranslateMode = false
            self.translator.stopWaiting()
            self.overlay.hide()
            self.retryItem.isEnabled = true
            self.setStatus("Engine stopped (\(code)) — Retry")
        }
        bridge.onCommandState = { [weak self] in self?.commandStateChanged($0, $1) }
        bridge.onCommandText = { [weak self] in self?.commandTextChanged($0, $1, $2) }
        bridge.start(config: config, isAppStart: isAppStart)
    }

    private func clearRetry() {
        (retryJobId, retryTranslates) = (nil, false)
        translator.forget()
        retryItem.isEnabled = false
    }

    /// Pastes only into the app that was in front when the keys went down.
    private func deliver(_ text: String, to target: pid_t?) {
        if !AXIsProcessTrusted() {
            // Without Accessibility the synthetic Cmd+V is dropped silently; keep the text instead.
            NSPasteboard.general.put(text, isPrivate: !config.keepRecordings)
            setStatus("Copied — grant Accessibility to auto-paste")
        } else if let target, NSWorkspace.shared.frontmostApplication?.processIdentifier == target {
            paste(text)
            setStatus("Ready")
        } else {
            // Focus moved (or no hotkey target, e.g. menu retry): never paste into the wrong app.
            NSPasteboard.general.put(text, isPrivate: !config.keepRecordings)
            setStatus("Copied to clipboard (focus changed)")
        }
    }

    private func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        pb.put(text, isPrivate: true)
        let ours = pb.changeCount

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            self.simulatePaste()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard pb.changeCount == ours else { return }  // The user copied something meanwhile.
                pb.clearContents()
                if !saved.isEmpty { pb.writeObjects(saved) }
            }
        }
    }

    private func simulatePaste() {
        let src = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    // — Actions —

    @objc private func retryLastJob() {
        guard !isDictating, !translator.isBusy else { return }
        if translator.failed != nil || retryTranslates, !Translation.isAllowed(ModelUse.translation.saved.provider) {
            return askToTranslate { [weak self] in self?.retryLastJob() }  // another provider was chosen meanwhile
        }
        retryItem.isEnabled = false
        if let text = translator.failed { return translate(text) }
        if bridge.isRunning {
            isReady = false
            setStatus("Retrying...")
            isTranslateMode = retryTranslates
            if isTranslateMode { prepareTranslator() }
            bridge.retry(jobId: retryJobId)
        } else {
            startEngine()
        }
    }

    @objc private func openSettings() {
        if settings == nil {
            settings = SettingsController(config: config)
            settings?.onSave = { [weak self] c in
                guard let self else { return }
                let isSame = c.forEngine == self.config.forEngine
                self.config = c
                self.commandChord.keys = Shortcut.command.keys
                self.turnOffCommandMode()
                if isSame, self.bridge.isRunning { return }  // the engine has no part in the other settings
                self.isDictating = false
                self.isReady = false
                self.isTranslateMode = false
                self.translator.stopWaiting()
                (self.retryJobId, self.retryTranslates) = (nil, false)
                self.retryItem.isEnabled = self.translator.failed != nil
                self.setStatus("Restarting...")
                DispatchQueue.global().async {
                    self.bridge.stop()
                    DispatchQueue.main.async {
                        self.startEngine()
                    }
                }
            }
        }
        settings?.show()
    }

    @objc private func openPermissions() { permissions.show() }
    @objc private func openDownloads() { downloads.show() }

    @objc private func quit() {
        turnOffCommandMode()
        translator.stop()
        DispatchQueue.global().async { self.bridge.stop() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
    }
    func applicationWillTerminate(_ n: Notification) {
        turnOffCommandMode()
        translator.stop()
        PrivateFolder.deleteAll()
        bridge.stop()
    }
}
