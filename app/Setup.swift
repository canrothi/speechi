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

// ─── Setup Window ───────────────────────────────────────────────────────

/// What is being downloaded, which permissions are missing and which keys to hold. Opens by itself only when something needed is missing.
@MainActor
class SetupController: NSObject, NSWindowDelegate {
    private struct Row { let state: NSTextField, button: NSButton }
    private struct Download { let row: Row, bar: NSProgressIndicator, problem: NSTextField }

    private var window: NSWindow?, clock: Timer?
    private var speech: Download!
    private var permissions: [Permission: Row] = [:], shortcuts: [NSTextField] = []
    var speechState = DownloadState.unknown { didSet { refresh() } }
    var speechName = ""
    var onRetrySpeech: (() -> Void)?
    var isVisible: Bool { window?.isVisible == true }

    func show() {
        FrontApp.remember()
        if window == nil { window = makeWindow() }
        refresh()
        clock?.invalidate()
        // macOS does not tell an app that a permission was given.
        clock = .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Speechi: Permissions and Downloads"
        w.delegate = self
        w.isReleasedWhenClosed = false
        w.center()
        let v = w.contentView!

        func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, small: Bool = false) -> NSTextField {
            let l = NSTextField(labelWithString: text)
            l.frame = NSRect(x: x, y: y, width: width, height: small ? 16 : 20)
            l.lineBreakMode = .byTruncatingTail
            if small { l.font = .systemFont(ofSize: 11); l.textColor = .secondaryLabelColor }
            v.addSubview(l)
            return l
        }
        func row(_ title: String, _ use: String, y: CGFloat, action: Selector) -> Row {
            _ = label(title, 20, y, 140)
            let state = label("", 165, y, 240)
            _ = label(use, 165, y - 18, 375, small: true)
            let button = NSButton(title: "", target: self, action: action)
            button.bezelStyle = .rounded
            button.frame = NSRect(x: 415, y: y - 6, width: 125, height: 32)
            v.addSubview(button)
            return Row(state: state, button: button)
        }
        func download(_ title: String, _ use: String, y: CGFloat, action: Selector) -> Download {
            let bar = NSProgressIndicator(frame: NSRect(x: 165, y: y - 36, width: 375, height: 12))
            bar.isIndeterminate = false
            v.addSubview(bar)
            let problem = label("", 165, y - 50, 375, small: true)
            problem.frame.size.height = 30
            problem.maximumNumberOfLines = 2
            problem.lineBreakMode = .byWordWrapping
            problem.textColor = .systemRed
            return Download(row: row(title, use, y: y, action: action), bar: bar, problem: problem)
        }

        speech = download("Speech model:", "Turns speech into text on this Mac. Dictation starts when it is here.", y: 360, action: #selector(retrySpeech))
        for (i, permission) in Permission.allCases.enumerated() {
            let r = row(permission.title + ":", permission.use, y: 285 - 50 * CGFloat(i), action: #selector(askPermission))
            r.button.tag = i
            permissions[permission] = r
        }

        _ = label("Shortcuts:", 20, 135, 140)
        for i in Shortcut.allCases.indices { shortcuts.append(label("", 165, 135 - 22 * CGFloat(i), 375)) }
        _ = label("Change them in Settings. This window is in the menu of Speechi's icon in the menu bar.", 20, 62, 520, small: true)

        let done = NSButton(title: "Close", target: self, action: #selector(close))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        done.frame = NSRect(x: 450, y: 14, width: 90, height: 32)
        v.addSubview(done)
        return w
    }

    func refresh() {
        guard window != nil else { return }
        show(speechState, in: speech, name: speechName, button: { if case .failed = speechState { "Try Again" } else { nil } }())
        for (permission, row) in permissions {
            let isGiven = permission.isGiven
            row.state.stringValue = isGiven ? "✓ Allowed" : permission == .screenRecording ? "Not allowed (optional)" : "Not allowed yet"
            row.state.textColor = isGiven || permission == .screenRecording ? .labelColor : .systemRed
            row.button.title = "Allow…"
            row.button.isHidden = isGiven
        }
        for (label, shortcut) in zip(shortcuts, Shortcut.allCases) { label.stringValue = "\(shortcut.name) — \(shortcut.use)" }
    }

    private func show(_ state: DownloadState, in download: Download, name: String, button: String?) {
        let row = download.row, bar = download.bar
        row.state.textColor = .labelColor
        download.problem.stringValue = ""
        bar.isHidden = true
        switch state {
        case .unknown: row.state.stringValue = "…"
        case .running(let done, let total):
            row.state.stringValue = "\(DownloadState.size(done)) of \(DownloadState.size(total))"
            bar.maxValue = Double(max(total, 1))
            bar.doubleValue = Double(done)
            bar.isHidden = false
        case .failed(let message):
            row.state.stringValue = "Download failed"
            row.state.textColor = .systemRed
            download.problem.stringValue = message
        case .ready: row.state.stringValue = "✓ Ready" + (name.isEmpty ? "" : ": \(name)")
        }
        row.button.title = button ?? ""
        row.button.isHidden = button == nil
    }

    @objc private func retrySpeech() { onRetrySpeech?() }
    @objc private func askPermission(_ sender: NSButton) { Permission.allCases[sender.tag].ask() }

    @objc private func close() {
        clock?.invalidate()
        window?.orderOut(nil)
        FrontApp.goBack()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        close()
        return false
    }
}
