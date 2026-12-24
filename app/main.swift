import AppKit

// ─── Main ───────────────────────────────────────────────────────────────

let app = NSApplication.shared
let arguments = CommandLine.arguments
if arguments.count > 2, arguments[1] == "--dump-screen" {
    runDiagnostic(to: arguments[2]) { await dumpScreen(arguments.dropFirst(3).first) }
} else if arguments.count > 3, arguments[1] == "--selftest-hands", let pid = pid_t(arguments[3]) {
    runDiagnostic(to: arguments[2]) { await selftestHands(pid, cover: arguments.dropFirst(4).first.flatMap { pid_t($0) }) }
} else {
    let delegate = MainActor.assumeIsolated { AppDelegate() }
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }  // the app does not keep its delegate alive
}

// ─── Diagnostics ────────────────────────────────────────────────────────

// Started with `open -n -g Speechi.app --args ...`, so that macOS gives them Speechi's permissions. No hotkeys, menu-bar icon or engine.
func runDiagnostic(to path: String, _ work: @escaping () async -> [String: Any]) {
    Task { @MainActor in
        var out = await work()
        out["accessibility"] = AXIsProcessTrusted()
        out["screenRecording"] = CGPreflightScreenCaptureAccess()
        try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
        exit(0)
    }
    app.run()
}

/// `--dump-screen OUT.json [BUNDLE_ID or PID]`: what command mode reads of an app's front window, three times.
func dumpScreen(_ which: String?) async -> [String: Any] {
    let target = which.map { pid_t($0).flatMap(NSRunningApplication.init(processIdentifier:)) ?? NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
        ?? NSWorkspace.shared.frontmostApplication
    guard let target else { return ["error": "app is not running"] }
    let eyes = AccessibilityEyes()
    var looks: [[String: Any]] = []
    for _ in 0..<3 {
        do {
            let screen = try await eyes.look(at: target), r = eyes.report
            func row(_ l: ScreenLine) -> [String: Any] {
                ["n": l.number, "role": l.role, "name": l.name, "value": l.value ?? NSNull(), "editable": l.isEditable, "secure": l.isSecure, "selected": l.isSelected,
                 "frame": [l.frame.minX, l.frame.minY, l.frame.width, l.frame.height].map { Int($0) }]
            }
            looks.append(["wakeMs": r.wakeMs, "treeMs": r.treeMs, "pictureMs": r.pictureMs, "nodes": r.nodes, "webNodes": r.webNodes, "cut": r.cut, "vision": r.vision,
                          "pictureBytes": screen.picture?.count ?? 0, "app": screen.app, "window": screen.window,
                          "focused": screen.focused.map(row) ?? NSNull(), "lines": screen.lines.map(row)])
        } catch { looks.append(["error": "\(error)"]) }
        try? await Task.sleep(for: .milliseconds(300))
    }
    eyes.release()
    return ["looks": looks]
}

/// `--selftest-hands OUT.json PID [PID of a second window on top of the first]`: clicks and types in the window of `tests/hands_window.swift` only. It takes the pointer and the focus for a few
/// seconds, so it runs only when nobody has touched the Mac for a minute, and ends at the first touch.
func selftestHands(_ pid: pid_t, cover: pid_t?) async -> [String: Any] {
    guard CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) > 60 else { return ["skipped": "the Mac is in use"] }
    guard let target = NSRunningApplication(processIdentifier: pid) else { return ["error": "no test window"] }
    let eyes = AccessibilityEyes(), hands = SystemHands(), former = NSWorkspace.shared.frontmostApplication
    let pointer = CGEvent(source: nil)?.location ?? .zero, start = Date(), clipboard = NSPasteboard.general.string(forType: .string)
    var steps: [String] = []
    func line(_ name: String, _ index: Int = 0) async throws -> (ScreenLine, Screen) {
        let screen = try await eyes.look(at: target), found = screen.lines.filter { $0.name == name }
        guard found.indices.contains(index) else { throw CommandFailure.notFound(name) }
        return (found[index], screen)
    }
    func step(_ name: String, _ want: String, _ work: () async throws -> String) async {
        let t = Date()
        var got: String
        do { got = try await work() } catch { got = "\(error)" }
        steps.append("\(got == want ? "ok" : "FAIL") \(name): \(got) (\(ms(t)) ms)")
    }
    hands.beginTask()
    if let cover {
        await step("covered by another window", "covered(\"Go\")") {
            let (button, screen) = try await line("Go")
            try await hands.click(button, on: screen)
            return "clicked"
        }
        NSRunningApplication(processIdentifier: cover)?.forceTerminate()
    }
    AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    try? await Task.sleep(for: .milliseconds(300))
    await step("type appends", "Old çığ, İyi günler") {
        let (field, screen) = try await line("Subject")
        try await hands.type("çığ, İyi günler", into: field, on: screen)
        try await hands.settle(limit: 1)
        return try await line("Subject").0.value ?? ""
    }
    await step("type continues in the focused field", "Old çığ, İyi günler Nasılsın?") {
        try await hands.type("Nasılsın?", into: nil, on: try await line("Subject").1)
        return try await line("Subject").0.value ?? ""
    }
    await step("click", "pressed 1") {
        let (button, screen) = try await line("Go")
        try await hands.click(button, on: screen)
        try await hands.settle(limit: 1)
        return try await line("pressed 1").0.name
    }
    await step("click the second of two equal buttons", "pressed 3") {
        let (button, screen) = try await line("Same", 1)
        try await hands.click(button, on: screen)
        try await hands.settle(limit: 1)
        return try await line("pressed 3").0.name
    }
    await step("risk name under the point", "Go") {
        let button = try await line("Go").0
        return await eyes.name(at: CGPoint(x: button.frame.midX, y: button.frame.midY)) ?? "nil"
    }
    await step("password field, named", "passwordField") {
        let (field, screen) = try await line("Password")
        try await hands.type("x", into: field, on: screen)
        return "typed"
    }
    await step("password field, focused", "passwordField") {
        let (field, screen) = try await line("Password")
        try await hands.click(field, on: screen)
        try await hands.type("x", into: nil, on: screen)
        return "typed"
    }
    await step("line that is gone", "notFound(\"Gone\")") {
        let (b, screen) = try await line("Go")
        try await hands.click(ScreenLine(number: 1, role: b.role, name: "Gone", value: nil, frame: b.frame, isEditable: false, isSecure: false, isSelected: false), on: screen)
        return "clicked"
    }
    await step("key outside the list", "failed(\"key not allowed: cmd+q\")") { try await hands.press("cmd+q"); return "pressed" }
    await step("allowed key", "pressed") { try await hands.press("tab"); return "pressed" }
    await step("clipboard is back", "true") { "\(NSPasteboard.general.string(forType: .string) == clipboard)" }
    await step("a movement that is not ours stops", "stoppedByUser") {
        let here = CGEvent(source: nil)?.location ?? .zero
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: here.x + 20, y: here.y), mouseButton: .left)?.post(tap: .cghidEventTap)
        try await Task.sleep(for: .milliseconds(100))
        try await hands.press("tab")
        return "went on"
    }
    hands.endTask()
    CGWarpMouseCursorPosition(pointer)
    target.terminate()
    if let former { AXUIElementSetAttributeValue(AXUIElementCreateApplication(former.processIdentifier), kAXFrontmostAttribute as CFString, kCFBooleanTrue) }
    return ["steps": steps, "seconds": Date().timeIntervalSince(start)]
}
