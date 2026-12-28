import AppKit
import AVFoundation

// ─── The app's own Python ───────────────────────────────────────────────

enum Engine {
    /// A process of the engine script with the Python inside the app. `-I`: nothing of the user's own Python gets in;
    /// `-B`: nothing is written into the signed bundle.
    static func process(_ arguments: [String] = []) -> Process {
        let resources = Bundle.main.resourcePath ?? (ProcessInfo.processInfo.arguments[0] as NSString).deletingLastPathComponent
        let process = Process()
        process.executableURL = URL(fileURLWithPath: resources + "/python/bin/python3.12")
        process.arguments = ["-I", "-B", "-u", resources + "/speechi_engine.py"] + arguments
        try? FileManager.default.createDirectory(atPath: CONFIG_DIR, withIntermediateDirectories: true)
        process.currentDirectoryURL = URL(fileURLWithPath: CONFIG_DIR)
        return process
    }
}

/// Speechi without a window would stay the active app: back to the one the user came from.
@MainActor
enum FrontApp {
    private static var cameFrom: NSRunningApplication?

    /// Before a window of ours takes the focus.
    static func remember() {
        if !NSApp.isActive { cameFrom = NSWorkspace.shared.frontmostApplication }
    }

    /// After a window of ours is gone; nothing happens while another one is open.
    static func goBack() {
        guard NSApp.isActive, let cameFrom, !NSApp.windows.contains(where: { $0.isVisible && $0.styleMask.contains(.titled) }) else { return }
        NSApp.yieldActivation(to: cameFrom)
        cameFrom.activate()
    }
}

// ─── Permissions ────────────────────────────────────────────────────────

enum Permission: CaseIterable {
    case microphone, accessibility, screenRecording

    /// Without these two dictation does not work; the third one only gives command mode a picture of the screen.
    static var isNeededOneMissing: Bool { !Permission.microphone.isGiven || !Permission.accessibility.isGiven }

    var title: String {
        switch self {
        case .microphone: "Microphone"
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen Recording"
        }
    }
    var use: String {
        switch self {
        case .microphone: "To hear you while you hold a shortcut or command mode is on."
        case .accessibility: "To notice the shortcuts and to put the text where you type."
        case .screenRecording: "Only for command mode: to see the screen. May need a restart."
        }
    }
    var isGiven: Bool {
        switch self {
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .accessibility: AXIsProcessTrusted()
        case .screenRecording: CGPreflightScreenCaptureAccess()
        }
    }

    /// macOS lists an app in System Settings only after the app has asked; it shows its own question at most once or twice.
    @MainActor func ask() {
        switch self {
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { return AVCaptureDevice.requestAccess(for: .audio) { _ in } }
            open("Privacy_Microphone")
        case .accessibility:
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
            open("Privacy_Accessibility")
        case .screenRecording:
            UserDefaults.standard.set(true, forKey: Self.askedForScreenRecording)
            CGRequestScreenCaptureAccess()
            open("Privacy_ScreenCapture")
        }
    }
    static let askedForScreenRecording = "askedForScreenRecording"

    private func open(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
}

// ─── Downloads ──────────────────────────────────────────────────────────

enum DownloadState: Equatable {
    case unknown, running(done: Int, total: Int), failed(String), ready

    var percent: Int? { if case .running(let done, let total) = self, total > 0 { done * 100 / total } else { nil } }
    static func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
}

/// A speech model on this Mac, as the engine lists it. `file` is its name for the engine.
struct DownloadedModel {
    let file: String, title: String, size: Int, isInUse: Bool

    init?(_ json: [String: Any]) {
        guard let file = json["file"] as? String, let model = json["model"] as? String, let size = json["size"] as? Int else { return nil }
        let codes = json["languages"] as? [String] ?? [], languages = codes.map { code in SpeechiConfig.languageCodes.first { $0.value == code }?.key ?? code }
        let name = SettingsController.speechModels.first { $0.repo == model }?.title.components(separatedBy: " (")[0] ?? "TinyASR"
        title = name + (languages.isEmpty ? "" : ": " + languages.joined(separator: ", ")) + (json["complete"] as? Bool == true ? "" : " (unfinished)")
        (self.file, self.size, isInUse) = (file, size, json["inUse"] as? Bool == true)
    }
}

// ─── Windows of the menu ────────────────────────────────────────────────

/// A window with rows: a name, its state, what it is for, and a button.
@MainActor
class RowsWindow: NSObject, NSWindowDelegate {
    struct Row { let state: NSTextField, button: NSButton }

    fileprivate var window: NSWindow?
    private let title: String, height: CGFloat
    /// At the first start both windows open: while the neighbour is there, this one opens below it.
    weak var neighbour: RowsWindow?
    var isVisible: Bool { window?.isVisible == true }

    init(title: String, height: CGFloat) { (self.title, self.height) = (title, height); super.init() }

    /// What is in the window, except the Close button.
    fileprivate func fill(_ v: NSView) {}
    func refresh() {}

    func show() {
        FrontApp.remember()
        if window == nil { window = makeWindow() }
        refresh()
        if !isVisible, let window, let other = neighbour?.window, other.isVisible {
            window.setFrameTopLeftPoint(NSPoint(x: other.frame.minX, y: other.frame.minY - 10))
            grow(window, by: 0)
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: height), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Speechi: \(title)"
        w.delegate = self
        w.isReleasedWhenClosed = false
        w.center()
        fill(w.contentView!)
        let done = NSButton(title: "Close", target: self, action: #selector(close))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        done.frame = NSRect(x: 450, y: 14, width: 90, height: 32)
        w.contentView!.addSubview(done)
        return w
    }

    /// The upper edge stays where it is, unless the lower one would leave the screen.
    fileprivate func grow(_ window: NSWindow, by change: CGFloat) {
        var frame = window.frame
        frame.size.height += change
        frame.origin.y = max(frame.minY - change, (window.screen ?? NSScreen.main)?.visibleFrame.minY ?? frame.minY - change)
        window.setFrame(frame, display: true)
    }

    fileprivate func label(_ text: String, in v: NSView, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, small: Bool = false) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.frame = NSRect(x: x, y: y, width: width, height: small ? 16 : 20)
        l.lineBreakMode = .byTruncatingTail
        if small { l.font = .systemFont(ofSize: 11); l.textColor = .secondaryLabelColor }
        v.addSubview(l)
        return l
    }

    fileprivate func row(_ title: String, _ use: String, in v: NSView, y: CGFloat, action: Selector) -> Row {
        _ = label(title, in: v, 20, y, 140)
        let state = label("", in: v, 165, y, 240)
        _ = label(use, in: v, 165, y - 18, 375, small: true)
        let button = NSButton(title: "", target: self, action: action)
        button.bezelStyle = .rounded
        button.frame = NSRect(x: 415, y: y - 6, width: 125, height: 32)
        v.addSubview(button)
        return Row(state: state, button: button)
    }

    @objc fileprivate func close() {
        window?.orderOut(nil)
        FrontApp.goBack()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        close()
        return false
    }
}

/// Which permissions are missing and which keys to hold. Opens by itself only when a needed one is missing.
@MainActor
final class PermissionsController: RowsWindow {
    private var permissions: [Permission: Row] = [:], shortcuts: [NSTextField] = [], clock: Timer?

    init() { super.init(title: "Permissions", height: 340) }

    override func show() {
        super.show()
        clock?.invalidate()
        // macOS does not tell an app that a permission was given.
        clock = .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }

    fileprivate override func fill(_ v: NSView) {
        for (i, permission) in Permission.allCases.enumerated() {
            let r = row(permission.title + ":", permission.use, in: v, y: 300 - 50 * CGFloat(i), action: #selector(askPermission))
            r.button.title = "Allow…"
            r.button.tag = i
            permissions[permission] = r
        }
        _ = label("Shortcuts:", in: v, 20, 150, 140)
        for i in Shortcut.allCases.indices { shortcuts.append(label("", in: v, 165, 150 - 22 * CGFloat(i), 375)) }
        _ = label("Change them in Settings. This window is in the menu of Speechi's icon in the menu bar.", in: v, 20, 72, 520, small: true)
    }

    override func refresh() {
        for (permission, row) in permissions {
            let isGiven = permission.isGiven
            row.state.stringValue = isGiven ? "✓ Allowed" : permission == .screenRecording ? "Not allowed (optional)" : "Not allowed yet"
            row.state.textColor = isGiven || permission == .screenRecording ? .labelColor : .systemRed
            row.button.isHidden = isGiven
        }
        for (label, shortcut) in zip(shortcuts, Shortcut.allCases) { label.stringValue = "\(shortcut.name) — \(shortcut.use)" }
    }

    @objc private func askPermission(_ sender: NSButton) { Permission.allCases[sender.tag].ask() }

    @objc fileprivate override func close() {
        clock?.invalidate()
        super.close()
    }
}

/// The chosen speech model with its download, and all that are on this Mac. Opens by itself when a download starts or has failed.
@MainActor
final class DownloadsController: RowsWindow {
    private var speech: Row!, bar: NSProgressIndicator!, problem: NSTextField!
    private var modelsTitle: NSTextField!, modelsUse: NSTextField!, modelsList: NSScrollView!
    var speechState = DownloadState.unknown {
        didSet {
            refresh()
            if isVisible, speechState.percent == nil || oldValue.percent == nil { onListModels?() }  // not with every step of a download
        }
    }
    var speechName = ""
    var models: [DownloadedModel] = [] { didSet { if let window { showModels(in: window) } } }
    var onRetrySpeech: (() -> Void)?, onListModels: (() -> Void)?, onDeleteModel: ((String) -> Void)?

    init() { super.init(title: "Downloads", height: 150) }

    override func show() {
        super.show()
        onListModels?()
    }

    override func makeWindow() -> NSWindow {
        let w = super.makeWindow()
        showModels(in: w)
        return w
    }

    fileprivate override func fill(_ v: NSView) {
        speech = row("Speech model:", "Turns speech into text on this Mac. Dictation starts when it is here.", in: v, y: 110, action: #selector(retrySpeech))
        speech.button.title = "Try Again"
        bar = NSProgressIndicator(frame: NSRect(x: 165, y: 74, width: 375, height: 12))
        bar.isIndeterminate = false
        v.addSubview(bar)
        problem = label("", in: v, 165, 60, 375, small: true)
        problem.frame.size.height = 30
        problem.maximumNumberOfLines = 2
        problem.lineBreakMode = .byWordWrapping
        problem.textColor = .systemRed
        for view in v.subviews { view.autoresizingMask = .minYMargin }  // the list of models makes room below them

        modelsTitle = label("Downloaded models:", in: v, 20, 0, 140)
        modelsUse = label("A deleted one is downloaded again when you choose it in Settings.", in: v, 165, 0, 375, small: true)
        modelsList = NSScrollView()
        modelsList.hasVerticalScroller = true
        modelsList.autohidesScrollers = true
        modelsList.drawsBackground = false
        v.addSubview(modelsList)
    }

    override func refresh() {
        guard window != nil else { return }
        speech.state.textColor = .labelColor
        problem.stringValue = ""
        bar.isHidden = true
        speech.button.isHidden = true
        switch speechState {
        case .unknown: speech.state.stringValue = "…"
        case .running(let done, let total):
            speech.state.stringValue = "\(DownloadState.size(done)) of \(DownloadState.size(total))"
            bar.maxValue = Double(max(total, 1))
            bar.doubleValue = Double(done)
            bar.isHidden = false
        case .failed(let message):
            speech.state.stringValue = "Download failed"
            speech.state.textColor = .systemRed
            speech.button.isHidden = false
            problem.stringValue = message
        case .ready: speech.state.stringValue = "✓ Ready" + (speechName.isEmpty ? "" : ": \(speechName)")
        }
    }

    private final class TopDown: NSView { override var isFlipped: Bool { true } }

    /// One row for each model, six at a time in sight.
    private func showModels(in window: NSWindow) {
        let row: CGFloat = 30, list = row * CGFloat(min(models.count, 6)), height = 150 + (models.isEmpty ? 0 : list + 34)
        grow(window, by: height - window.contentView!.frame.height)
        for view in [modelsTitle, modelsUse, modelsList] as [NSView] { view.isHidden = models.isEmpty }
        modelsTitle.frame.origin.y = 58 + list
        modelsUse.frame.origin.y = 60 + list
        modelsList.frame = NSRect(x: 0, y: 52, width: 560, height: list)

        let rows = TopDown(frame: NSRect(x: 0, y: 0, width: 560, height: row * CGFloat(models.count)))
        for (i, model) in models.enumerated() {
            let name = NSTextField(labelWithString: model.title), size = NSTextField(labelWithString: DownloadState.size(model.size))
            name.lineBreakMode = .byTruncatingTail
            size.alignment = .right
            let button = NSButton(title: model.isInUse ? "In Use" : "Delete", target: self, action: #selector(deleteModel))
            button.bezelStyle = .rounded
            button.isEnabled = !model.isInUse
            button.toolTip = model.isInUse ? "Choose another speech model in Settings first." : nil
            button.tag = i
            for (view, x, y, width, height) in [(name, 40, 6, 285, 20), (size, 325, 6, 80, 20), (button, 415, 0, 125, 32)] as [(NSView, CGFloat, CGFloat, CGFloat, CGFloat)] {
                view.frame = NSRect(x: x, y: row * CGFloat(i) + y, width: width, height: height)
                rows.addSubview(view)
            }
        }
        modelsList.documentView = rows
    }

    @objc private func retrySpeech() { onRetrySpeech?() }
    @objc private func deleteModel(_ sender: NSButton) { onDeleteModel?(models[sender.tag].file) }
}
