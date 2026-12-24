import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

// Voice command mode, the hands: opens apps, clicks, types and presses keys; stops as soon as the user touches the Mac.

// ─── Names, keys, stop rule (pure) ──────────────────────────────────────

enum AppNames {
    /// The app a spoken name means, as an index; nil when nothing fits well or several fit equally and not exactly one of them runs.
    static func best(_ spoken: String, in apps: [(names: [String], isRunning: Bool)]) -> Int? {
        let forms = forms(of: spoken)
        let scores = apps.map { app in app.names.map { score(forms, words($0)) }.max() ?? 0 }
        guard let top = scores.max(), top > 0 else { return nil }
        let fits = scores.indices.filter { scores[$0] == top }
        let running = fits.filter { apps[$0].isRunning }
        return fits.count == 1 ? fits[0] : running.count == 1 ? running[0] : nil
    }

    static func words(_ text: String) -> [String] {
        text.replacingOccurrences(of: "ı", with: "i").folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en"))
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    // Turkish case endings after `words` folded them (ı and ü are i and u).
    private static let endings = ["i", "u", "yi", "yu", "ni", "nu", "e", "a", "ye", "ya", "ne", "na", "de", "da", "te", "ta", "nde", "nda",
                                  "den", "dan", "ten", "tan", "nden", "ndan", "in", "un", "nin", "nun"]

    /// The words as heard first, then without what Turkish adds: "Chrome'u", "Takvimi", "Slack uygulamasını".
    private static func forms(of spoken: String) -> [[String]] {
        let marks = CharacterSet(charactersIn: "'’‘`´")
        var out = [words(spoken.components(separatedBy: marks).joined())]
        var bases = [words(spoken.split(separator: " ").map { $0.components(separatedBy: marks)[0] }.joined(separator: " "))]
        if let last = out[0].last, ["uygulama", "program"].contains(where: last.hasPrefix) || last == "app" { bases.append(Array(out[0].dropLast())) }
        for base in [out[0]] + bases {
            out.append(base)
            guard let last = base.last else { continue }
            for ending in endings where last.hasSuffix(ending) && last.count - ending.count >= 3 {
                let stem = String(last.dropLast(ending.count))
                out.append(base.dropLast() + [stem])
                if stem.hasSuffix("g") { out.append(base.dropLast() + [stem.dropLast() + "k"]) }  // Müziği
            }
        }
        return out.filter { !$0.isEmpty }
    }

    private static func score(_ forms: [[String]], _ name: [String]) -> Int {
        let whole = name.joined()
        if forms[..<min(1, forms.count)].contains(where: { $0.joined() == whole }) { return 4 }
        if forms.contains(where: { $0.joined() == whole }) { return 3 }
        if forms.contains(where: { form in form.joined().count >= 3 && form.allSatisfy(name.contains) }) { return 2 }
        // One letter heard wrong in a word of five, two from eight on.
        if forms.contains(where: { let s = $0.joined(); return min(s.count, whole.count) >= 5 && distance(s, whole) <= (min(s.count, whole.count) >= 8 ? 2 : 1) }) { return 1 }
        return 0
    }

    private static func distance(_ a: String, _ b: String) -> Int {
        let b = Array(b)
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for j in b.indices {
                let next = min(row[j] + 1, row[j + 1] + 1, diagonal + (x == b[j] ? 0 : 1))
                (diagonal, row[j + 1]) = (row[j + 1], next)
            }
        }
        return row[b.count]
    }
}

struct KeyPress: Equatable {
    let code: CGKeyCode
    let flags: CGEventFlags

    /// Which of these may be pressed, and which ask first, is decided in the runner.
    init?(_ text: String) {
        guard let combo = KeyCombo(text) else { return nil }
        let arrow: CGEventFlags = [.maskNumericPad, .maskSecondaryFn]
        let named: [String: (CGKeyCode, CGEventFlags)] = [
            "return": (36, []), "escape": (53, []), "tab": (48, []), "space": (49, []), "up": (126, arrow), "down": (125, arrow), "left": (123, arrow), "right": (124, arrow),
            "backspace": (51, []), "forwarddelete": (117, arrow), "home": (115, arrow), "end": (119, arrow),
        ]
        guard let (code, flags) = named[combo.key] ?? Self.code(for: combo.key, withCommand: combo.modifiers.contains("cmd")).map({ ($0, []) }) else { return nil }
        self.init(code: code, flags: flags.union(Self.flags(combo.modifiers)))
    }

    static func flags(_ held: [String]) -> CGEventFlags {
        let all: [String: CGEventFlags] = ["cmd": .maskCommand, "ctrl": .maskControl, "option": .maskAlternate, "shift": .maskShift]
        return held.reduce(into: []) { $0.insert(all[$1]!) }
    }

    /// The key that gives this letter or digit in the keyboard layout in use. Some layouts are different while Command is down.
    private static func code(for sign: String, withCommand: Bool) -> CGKeyCode? {
        guard Thread.isMainThread else { return DispatchQueue.main.sync { code(for: sign, withCommand: withCommand) } }
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(), let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes in
            let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress!
            return (0..<CGKeyCode(kVK_ANSI_Grave + 1)).first { code in
                var dead: UInt32 = 0, count = 0, out = [UniChar](repeating: 0, count: 4)
                UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), withCommand ? UInt32(cmdKey >> 8) : 0, UInt32(LMGetKbdType()),
                               OptionBits(1 << kUCKeyTranslateNoDeadKeysBit), &dead, 4, &count, &out)
                return String(utf16CodeUnits: out, count: count) == sign
            }
        }
    }

    init(code: CGKeyCode, flags: CGEventFlags) { (self.code, self.flags) = (code, flags) }
}

/// Decides when the user has taken over: any key or mouse button, or more than 6 points of movement, that did not come from us.
struct StopRule {
    enum Input { case button, moved(CGPoint) }
    private(set) var isStopped = false
    var pointer: CGPoint
    var movesFreelyUntil: TimeInterval = 0

    mutating func saw(_ input: Input, isOurs: Bool, at time: TimeInterval) {
        switch input {
        case .moved(let point):
            if isOurs || time < movesFreelyUntil { pointer = point } else if hypot(point.x - pointer.x, point.y - pointer.y) > 6 { isStopped = true }
        case .button:
            if !isOurs { isStopped = true }
        }
    }
}

enum Stroke {
    /// The way of the pointer in steps of at most 8 points; a straight way over 200 points takes longer ones, about 25 in all, and still meets every corner.
    static func way(_ points: [CGPoint], isCurve: Bool) -> [CGPoint] {
        let corners = isCurve ? curve(points) : points
        let length = zip(corners, corners.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        let stepLength = isCurve ? 8 : max(8, length / 25)
        return corners.prefix(1) + zip(corners, corners.dropFirst()).flatMap { a, b in
            let n = max(1, Int((hypot(b.x - a.x, b.y - a.y) / stepLength).rounded(.up)))
            return (1...n).map { CGPoint(x: a.x + (b.x - a.x) * CGFloat($0) / CGFloat(n), y: a.y + (b.y - a.y) * CGFloat($0) / CGFloat(n)) }
        }
    }

    /// Catmull-Rom: one smooth line through every point; without a corner where it ends at its first point.
    private static func curve(_ p: [CGPoint]) -> [CGPoint] {
        let last = p.count - 1, isClosed = p[0] == p[last]
        return [p[0]] + (0..<last).flatMap { i in
            let a = i > 0 ? p[i - 1] : isClosed ? p[last - 1] : p[0], b = p[i], c = p[i + 1], d = i + 1 < last ? p[i + 2] : isClosed ? p[1] : p[last]
            let n = max(1, Int((hypot(c.x - b.x, c.y - b.y) / 6).rounded(.up)))
            return (1...n).map { step in
                let t = CGFloat(step) / CGFloat(n)
                func at(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGFloat {
                    (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t * t + (3 * b - a - 3 * c + d) * t * t * t) / 2
                }
                return CGPoint(x: at(a.x, b.x, c.x, d.x), y: at(a.y, b.y, c.y, d.y))
            }
        }
    }
}

enum Typing {
    /// The text as it goes behind what the field already holds: a space between words that would touch, none before closing punctuation.
    static func text(_ text: String, after content: String) -> String {
        guard let last = content.last, !last.isWhitespace, let first = text.first, !first.isWhitespace, !",.;:!?)]…".contains(first) else { return text }
        return " " + text
    }
}

// ─── Finding a line again ───────────────────────────────────────────────

/// The element of a line the eyes have read, if it is still under the middle of the line.
enum LineFinder {
    static func element(of line: ScreenLine, pid: pid_t) -> AXUIElement? {
        let point = CGPoint(x: line.frame.midX, y: line.frame.midY)
        let hit = AX.hit(pid, point)
        if let hit {
            if let found = AX.ancestors(of: hit, max: 10).first(where: { element in AX.read(element).map { matches(element, $0.node, line) } ?? false }) { return found }
            // The hit test sometimes answers with a container of the element.
            if let found = search(below: hit, for: line, at: point, until: Date().addingTimeInterval(0.3)) { return found }
        }
        // Or with nothing, or with something beside it: look through the whole window.
        guard let window = AX.window(of: AXUIElementCreateApplication(pid)), hit.map({ !CFEqual($0, window) }) ?? true else { return nil }
        return search(below: window, for: line, at: point, until: Date().addingTimeInterval(0.3))
    }

    private static func matches(_ element: AXUIElement, _ node: AXNode, _ line: ScreenLine) -> Bool {
        guard let entry = ScreenLines.entry(node) else { return false }
        if entry.role == line.role, entry.name == line.name { return true }
        // Rows and links named by the texts in them, and cell texts that are fields.
        guard entry.name.isEmpty, entry.role == line.role || (line.role == "text" && ScreenLines.clean(node.value, max: ScreenLines.maxName) == line.name) else { return false }
        if line.role == "text" { return true }
        var reader = TreeReader(focus: nil, deadline: Date().addingTimeInterval(0.2))
        return reader.read(element).map { ScreenLines.build([$0]).lines.contains { $0.role == line.role && $0.name == line.name } } ?? false
    }

    private static func search(below element: AXUIElement, for line: ScreenLine, at point: CGPoint, until deadline: Date) -> AXUIElement? {
        guard Date() < deadline, let (node, children) = AX.read(element) else { return nil }
        if node.frame.contains(point), matches(element, node, line) { return element }
        // These show nothing outside their frame; other parents may.
        if node.frame.width > 0, node.frame.height > 0, !node.frame.contains(point), [kAXScrollAreaRole, kAXWindowRole, kAXSheetRole, "AXWebArea"].contains(node.role) { return nil }
        // Plain loop: lazy.compactMap.first evaluates the closure twice per level (exponential + traps on deadline).
        for child in TreeReader.visibleChildren(of: element, node, children) {
            if let found = search(below: child, for: line, at: point, until: deadline) { return found }
        }
        return nil
    }
}

// ─── Hands ──────────────────────────────────────────────────────────────

extension NSPasteboard {
    /// `isPrivate`: clipboard managers are asked not to record the text, and it is not offered to the user's other devices.
    func put(_ text: String, isPrivate: Bool) {
        if isPrivate { prepareForNewContents(with: .currentHostOnly) } else { clearContents() }
        setString(text, forType: .string)
        guard isPrivate else { return }
        for type in ["org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType"] { setData(Data(), forType: PasteboardType(type)) }
    }
}

final class SystemHands: CommandHands, PlayHands, @unchecked Sendable {
    private static let ourMark: Int64 = 0x5370_6565_6368_69  // "Speechi", in every event we send
    private let lock = NSLock()
    private var rule: StopRule?  // set by beginTask
    /// false = what is copied for the user stays out of clipboard managers too, like what is typed.
    @MainActor var keepsTexts: () -> Bool = { true }
    private var monitor: Any?
    private var before: Look?    // the window just before the last action
    private var spotArea: CGRect?  // around what the last action clicked; nil when it was no click
    private var selection = false
    private var typedUnseen = ""  // what the field of a window without Accessibility got last
    private static let selectAllKeys = ["cmd+l", "cmd+f", "cmd+a"]
    /// These keys leave the old text selected: the next text replaces it.
    private var selectedAll: Bool {
        get { lock.withLock { selection } }
        set { lock.withLock { selection = newValue } }
    }

    // — Stop watch —

    func beginTask(afterAnswer: Bool = false) {
        endTask()
        lock.withLock {
            rule = StopRule(pointer: CGEvent(source: nil)?.location ?? .zero, movesFreelyUntil: afterAnswer ? ProcessInfo.processInfo.systemUptime + 1 : 0)
        }
        onMain {
            self.monitor = NSEvent.addGlobalMonitorForEvents(matching: [
                .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            ]) { [weak self] event in
                guard let self, let cg = event.cgEvent else { return }
                let isOurs = cg.getIntegerValueField(.eventSourceUserData) == Self.ourMark
                let isMove = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(event.type)
                self.lock.withLock { self.rule?.saw(isMove ? .moved(cg.location) : .button, isOurs: isOurs, at: ProcessInfo.processInfo.systemUptime) }
            }
        }
    }

    /// A stop stays in force until the next `beginTask`, so that a call still running ends too.
    func endTask() {
        onMain {
            if let monitor = self.monitor { NSEvent.removeMonitor(monitor) }
            self.monitor = nil
        }
        selectedAll = false
    }

    private func onMain(_ work: () -> Void) { Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work) }

    private func check() throws {
        if lock.withLock({ rule?.isStopped ?? false }) { throw CommandFailure.stoppedByUser }
        try Task.checkCancellation()
    }

    func wait(_ seconds: TimeInterval) async throws {
        let end = Date().addingTimeInterval(seconds)
        try check()
        while case let left = end.timeIntervalSinceNow, left > 0 {
            try await Task.sleep(for: .seconds(min(left, 0.03)))
            try check()
        }
    }

    /// True as soon as the condition holds, false after `limit` seconds.
    private func wait(upTo limit: TimeInterval, until condition: () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(limit)
        while !condition() {
            if Date() > end { return false }
            try await wait(0.03)
        }
        return true
    }

    // — Open —

    func open(app spoken: String) async throws {
        try check()
        func find(_ apps: [(url: URL, names: [String], isRunning: Bool)]) -> URL? { AppNames.best(spoken, in: apps.map { ($0.names, $0.isRunning) }).map { apps[$0].url } }
        guard let app = find(Self.knownApps()) ?? find(Self.knownApps(maxAge: 1)) else { throw CommandFailure.notFound(spoken) }  // it may be new
        let isRunning = NSWorkspace.shared.runningApplications.contains { $0.bundleURL?.standardizedFileURL == app }
        try await open(spoken, reopen: isRunning ? app : nil) { config in try await NSWorkspace.shared.openApplication(at: app, configuration: config) }
    }

    func open(url: URL) async throws {
        guard ["http", "https"].contains(url.scheme?.lowercased()), url.host?.isEmpty == false else { throw CommandFailure.failed("only web addresses") }
        guard let browser = NSWorkspace.shared.urlForApplication(toOpen: url) else { throw CommandFailure.failed("no browser") }
        try await open(url.absoluteString) { config in try await NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: config) }
    }

    /// `reopen`: an app that runs already and may have no window left.
    private func open(_ what: String, reopen: URL? = nil, _ start: (NSWorkspace.OpenConfiguration) async throws -> NSRunningApplication) async throws {
        try check()
        await remember()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let app: NSRunningApplication
        do { app = try await start(config) } catch { throw CommandFailure.failed("could not open \(what)") }
        let pid = app.processIdentifier
        guard try await wait(upTo: 8, until: { Self.frontPID() == pid }) else { throw CommandFailure.failed("\(what) did not come to the front") }
        selectedAll = false
        let element = AXUIElementCreateApplication(pid), hasWindow = { AX.window(of: element) != nil }
        if let reopen, try await !wait(upTo: 0.35, until: hasWindow) {  // like a click on its Dock icon: the app opens a new window
            _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: ["-a", reopen.path])
        }
        _ = try await wait(upTo: reopen == nil ? 3 : 2.5, until: hasWindow)
    }

    func knownApp(_ spoken: String) async -> String? {
        let apps = Self.knownApps()
        return AppNames.best(spoken, in: apps.map { ($0.names, $0.isRunning) }).map { apps[$0].names[0] }
    }

    // — Quit —

    func runningApp(_ spoken: String) async -> [String]? { running(spoken)?.names }

    private func running(_ spoken: String) -> (app: NSRunningApplication, names: [String])? {
        let apps = Self.knownApps().filter { $0.isRunning }  // without Speechi itself
        guard let i = AppNames.best(spoken, in: apps.map { ($0.names, true) }),
              let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL?.standardizedFileURL == apps[i].url }), app.bundleIdentifier != "com.apple.finder"
        else { return nil }
        return (app, apps[i].names)
    }

    func quit(app name: String) async throws {
        try check()
        guard let app = running(name)?.app else { throw CommandFailure.failed("\(name) is not running") }
        await remember()
        try check()
        app.terminate()
        guard try await wait(upTo: 3, until: { app.isTerminated }) else { throw CommandFailure.failed("\(name) is still open, it may be asking you something") }
    }

    private static let appsLock = NSLock()
    private static var installed: (urls: [URL], at: Date) = ([], .distantPast), appNames: [URL: (id: String?, names: [String])] = [:]  // under `appsLock`

    /// What is installed is at most `maxAge` seconds old, what runs is always from now.
    static func knownApps(maxAge: TimeInterval = 60) -> [(url: URL, names: [String], isRunning: Bool)] {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap { $0.bundleURL?.standardizedFileURL }
        let isRunning = Set(running)
        return appsLock.withLock {
            if Date().timeIntervalSince(installed.at) > maxAge { (installed, appNames) = ((installedApps(), Date()), [:]) }
            var seen = Set<URL>(), seenIDs = Set<String>()
            return (running + installed.urls).compactMap { url in
                guard seen.insert(url).inserted else { return nil }
                let app = appNames[url] ?? names(of: url)
                appNames[url] = app
                // Two copies of one app are one app; the running copy comes first.
                if let id = app.id, id == Bundle.main.bundleIdentifier || !seenIDs.insert(id).inserted { return nil }
                return (url, app.names, isRunning.contains(url))
            }
        }
    }

    private static func installedApps() -> [URL] {
        let files = FileManager.default
        var urls: [URL] = []
        func addApps(in folder: URL, deeper: Bool) {
            for url in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [] {
                if url.pathExtension == "app" { urls.append(url.standardizedFileURL) } else if deeper, url.hasDirectoryPath { addApps(in: url, deeper: false) }
            }
        }
        for folder in ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"] { addApps(in: URL(fileURLWithPath: folder), deeper: true) }
        return urls + [URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")]
    }

    private static func names(of url: URL) -> (id: String?, names: [String]) {
        let bundle = Bundle(url: url), shown = FileManager.default.displayName(atPath: url.path)
        var names = [url.deletingPathExtension().lastPathComponent, shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown]
        // Apple's apps have Turkish names that are said aloud whatever the language of the system is.
        if let table = bundle?.url(forResource: "InfoPlist", withExtension: "loctable"), let all = NSDictionary(contentsOf: table), let turkish = all["tr"] as? [String: Any] {
            names += ["CFBundleDisplayName", "CFBundleName"].compactMap { turkish[$0] as? String }
        }
        return (bundle?.bundleIdentifier, names)
    }

    private static func frontPID() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    // — Click —

    func click(_ line: ScreenLine, on screen: Screen, _ click: Click = Click()) async throws {
        try check()
        let point = CGPoint(x: line.frame.midX, y: line.frame.midY)
        guard try await isStillThere(line, screen.pid) else { throw CommandFailure.notFound(line.name) }
        await remember(around: Self.spot(around: line.frame))
        try await press(at: point, pid: screen.pid, name: line.name, click)
    }

    private func isStillThere(_ line: ScreenLine, _ pid: pid_t) async throws -> Bool {
        if LineFinder.element(of: line, pid: pid) != nil { return true }
        try await wait(0.08)  // the first hit test in web content may answer for the page before
        if LineFinder.element(of: line, pid: pid) != nil { return true }
        // A text that only Vision could read has no element: read the picture again.
        guard line.role == "text", let element = AX.window(of: AXUIElementCreateApplication(pid)), let frame = AX.read(element)?.node.frame,
              let (window, image) = await WindowPicture.picture(pid: pid, title: AX.text(AX.value(element, kAXTitleAttribute)), frame: frame, width: { 2 * $0.frame.width }) else { return false }
        return WindowPicture.texts(in: image, frame: window.frame)
            .contains { ScreenLines.clean($0.text, max: ScreenLines.maxName) == line.name && $0.frame.contains(CGPoint(x: line.frame.midX, y: line.frame.midY)) }
    }

    func click(at point: CGPoint, name: String, on screen: Screen, _ click: Click) async throws {
        try check()
        guard await looksTheSame(around: point, as: screen) else { throw CommandFailure.notFound("the window looks different there now") }
        await remember(around: CGRect(x: point.x - 32, y: point.y - 32, width: 64, height: 64))
        try await press(at: point, pid: screen.pid, name: name, click)
    }

    /// The part of the picture around the point against the same part now. Only the old one was a JPEG; the limits below allow for its noise.
    private func looksTheSame(around point: CGPoint, as screen: Screen) async -> Bool {
        guard let old = screen.picture, let window = await WindowPicture.window(pid: screen.pid, frame: screen.frame), window.frame == screen.frame,
              let new = await WindowPicture.capture(window, width: screen.pictureSize.width) else { return false }
        let scale = screen.pictureSize.width / screen.frame.width
        let part = CGRect(x: (point.x - screen.frame.minX) * scale - 24, y: (point.y - screen.frame.minY) * scale - 14, width: 48, height: 28).integral
        let parts = [NSBitmapImageRep(data: old)?.cgImage, new].compactMap { $0?.cropping(to: part).map { Self.gray($0) } }
        return parts.count == 2 && zip(parts[0], parts[1]).filter { abs(Int($0) - Int($1)) > 40 }.count < 200  // 4 %: a blinking caret passes
    }

    private func press(at point: CGPoint, pid: pid_t, name: String, _ click: Click = Click()) async throws {
        guard TopWindow.owner(at: point) == pid else { throw CommandFailure.covered(name) }
        selectedAll = false
        typedUnseen = ""
        try check()
        lock.withLock { rule?.pointer = point }
        // The held keys are only a part of the mouse events: none is really down, so none can stay down or start a dictation.
        let held = KeyPress.flags(click.held), isRight = click.kind == .right, times = [.hover: 0, .double: 2, .triple: 3][click.kind] ?? 1
        let clicks: [(CGEventType, Int)] = (0..<times).flatMap { [(isRight ? .rightMouseDown : .leftMouseDown, $0 + 1), (isRight ? .rightMouseUp : .leftMouseUp, $0 + 1)] }
        for (type, count) in [(.mouseMoved, 0)] + clicks {
            send(type, at: point, held, count: count)
            // No stop between down and up. What reacts to the pointer needs more than one frame before the button goes down.
            try? await Task.sleep(for: .milliseconds(type == .mouseMoved ? 25 : 12))
        }
        try check()
    }

    // — Drag —

    func drag(_ points: [CGPoint], isCurve: Bool, held: [String], name: String, on screen: Screen) async throws {
        try check()
        await remember()
        // Not whether it looks the same: the strokes before have changed the picture.
        guard await isInPlace(screen) else { throw CommandFailure.notFound("the window has moved") }
        for end in [points[0], points[points.count - 1]] where TopWindow.owner(at: end) != screen.pid { throw CommandFailure.covered(name) }
        selectedAll = false
        typedUnseen = ""
        let way = Stroke.way(points, isCurve: isCurve), held = KeyPress.flags(held)
        var place = way[0]
        try check()
        lock.withLock { rule?.pointer = place }
        send(.mouseMoved, at: place, held)
        try await wait(0.012)
        send(.leftMouseDown, at: place, held, count: 1)
        defer { send(.leftMouseUp, at: place, held, count: 1) }  // also when the user stops here
        try await wait(0.08)
        for next in way.dropFirst() {
            place = next
            lock.withLock { rule?.pointer = next }
            send(.leftMouseDragged, at: next, held, count: 1)
            try await wait(0.008)
        }
        try await wait(0.08)
    }

    /// Whether the window is still where the picture was taken. Accessibility answers at once; listing all windows is slow, so only when it does not
    /// confirm the frame: `screen.frame` comes from that list, and some apps tell Accessibility another one.
    private func isInPlace(_ screen: Screen) async -> Bool {
        if AX.window(of: AXUIElementCreateApplication(screen.pid)).flatMap({ AX.read($0)?.node.frame }) == screen.frame { return true }
        return await WindowPicture.window(pid: screen.pid, frame: screen.frame)?.frame == screen.frame
    }

    private static let source = CGEventSource(stateID: .hidSystemState)

    private func send(_ type: CGEventType, at point: CGPoint, _ held: CGEventFlags = [], count: Int = 0) {
        let event = CGEvent(mouseEventSource: Self.source, mouseType: type, mouseCursorPosition: point, mouseButton: [.rightMouseDown, .rightMouseUp, .rightMouseDragged].contains(type) ? .right : .left)
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        event?.flags = held
        send(event)
    }

    private func send(_ event: CGEvent?) {
        event?.setIntegerValueField(.eventSourceUserData, value: Self.ourMark)
        event?.post(tap: .cghidEventTap)
    }

    private func send(_ key: KeyPress) {
        for isDown in [true, false] { send(key, isDown: isDown) }
    }

    private func send(_ key: KeyPress, isDown: Bool) {
        let event = CGEvent(keyboardEventSource: Self.source, virtualKey: key.code, keyDown: isDown)
        event?.flags = key.flags
        send(event)
    }

    // — Scroll —

    func scroll(_ way: Scroll, at line: ScreenLine?, on screen: Screen?) async throws -> Bool {
        try check()
        guard let pid = screen?.pid ?? Self.frontPID(), let window = AX.window(of: AXUIElementCreateApplication(pid)), let frame = AX.read(window)?.node.frame,
              let area = TreeReader.visible(line?.frame ?? frame, in: TreeReader.displays()) else { throw CommandFailure.failed("no window") }
        let point = CGPoint(x: area.midX, y: area.midY)
        guard TopWindow.owner(at: point) == pid else { throw CommandFailure.covered(line?.name ?? "the middle of the window") }
        try check()
        lock.withLock { rule?.pointer = point }
        send(.mouseMoved, at: point)
        try await wait(0.06)  // what lights up under the pointer is not a scroll
        let isPage = way != .top && way != .bottom, isSideways = way == .left || way == .right, events = 8
        let total = (isPage ? 0.7 : 30) * (isSideways ? frame.width : frame.height) * ([.down, .bottom, .right].contains(way) ? -1 : 1)
        let end = Date().addingTimeInterval(isPage ? 0 : 3)
        var moved = false
        repeat {
            await remember()
            for _ in 0..<events {
                let part = Int32(total / CGFloat(events))
                let event = CGEvent(scrollWheelEvent2Source: Self.source, units: .pixel, wheelCount: 2, wheel1: isSideways ? 0 : part, wheel2: isSideways ? part : 0, wheel3: 0)
                event?.location = point
                send(event)
                try await wait(0.012)
            }
            guard try await hasChanged(within: 0.5) else { return moved }
            moved = true
        } while Date() < end
        return true
    }

    private func hasChanged(within limit: TimeInterval) async throws -> Bool {
        guard let before else { return true }  // nothing to compare
        let end = Date().addingTimeInterval(limit)
        while Date() < end {
            if let now = await look(), now.differs(from: before) { return true }
            try await wait(0.03)
        }
        return false
    }

    // — Keys —

    func press(_ key: String, for seconds: TimeInterval = 0) async throws {
        guard let combo = KeyCombo(key), let press = KeyPress(key) else { throw CommandFailure.failed("key not allowed: \(key)") }
        try check()
        await remember()
        try check()
        if combo.isText, let pid = Self.frontPID(), try focusedField(pid, expected: nil) != nil { throw CommandFailure.notFound("a text field has the focus") }
        do {
            send(press, isDown: true)
            defer { send(press, isDown: false) }  // also when the user stops here
            if seconds > 0 { try await wait(seconds) }
        }
        selectedAll = Self.selectAllKeys.contains(combo.name)
        if selectedAll { typedUnseen = "" }
        try await wait(0.03)
    }

    // — Play —

    private var game: SCWindow?      // of the play that runs, as it was at the start
    private var shift: CGEventFlags = []  // while it is held: every event then says so, as with a real key

    func camera(on screen: Screen, width: CGFloat) async -> @Sendable () async -> Data? {
        let window = await WindowPicture.window(pid: screen.pid, frame: screen.frame)
        game = window
        return {
            guard let window else { return nil }
            return await WindowPicture.capture(window, width: width).flatMap(WindowPicture.jpeg)
        }
    }

    func check(inFront pid: pid_t) throws {
        try check()
        guard Self.frontPID() == pid else { throw CommandFailure.failed("another app came to the front") }
    }

    func key(_ key: String, isDown: Bool) {
        if key == "shift" {
            shift = isDown ? [.maskShift, CGEventFlags(rawValue: UInt64(NX_DEVICELSHIFTKEYMASK))] : []
            send(KeyPress(code: CGKeyCode(kVK_Shift), flags: shift), isDown: isDown)
        } else if let press = KeyPress(key) { send(KeyPress(code: press.code, flags: press.flags.union(shift)), isDown: isDown) }
    }

    var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    func move(to point: CGPoint, dragging button: PlayButton?) {
        lock.withLock { rule?.pointer = point }
        send(button == nil ? .mouseMoved : button == .left ? .leftMouseDragged : .rightMouseDragged, at: point, shift, count: button == nil ? 0 : 1)
    }

    func button(_ button: PlayButton, isDown: Bool, at point: CGPoint) {
        lock.withLock { rule?.pointer = point }
        send(button == .left ? (isDown ? .leftMouseDown : .leftMouseUp) : isDown ? .rightMouseDown : .rightMouseUp, at: point, shift, count: 1)
    }

    func wheel(up: Bool) { send(CGEvent(scrollWheelEvent2Source: Self.source, units: .line, wheelCount: 1, wheel1: up ? 3 : -3, wheel2: 0, wheel3: 0)) }

    func place(_ point: CGPoint, on screen: Screen) async -> PlayPlace {
        guard let game, let window = (CGWindowListCopyWindowInfo([.optionIncludingWindow], game.windowID) as? [[String: Any]])?.first,
              let dict = window[kCGWindowBounds as String] as? NSDictionary, let now = CGRect(dictionaryRepresentation: dict),
              now.insetBy(dx: -1, dy: -1).contains(screen.frame), screen.frame.insetBy(dx: -1, dy: -1).contains(now) else { return .moved }
        return screen.frame.contains(point) && TopWindow.owner(at: point) == screen.pid ? .free : .covered
    }

    func texts(around points: [CGPoint], on screen: Screen) async -> [String]? {
        // The whole window and then a crop: which origin a source rectangle has for a window is not documented.
        guard let game, let image = await WindowPicture.capture(game, width: 2 * screen.frame.width) else { return nil }
        let scale = CGFloat(image.width) / screen.frame.width
        var texts: [String] = []
        for point in points {
            let part = CGRect(x: point.x - 180, y: point.y - 36, width: 360, height: 72).intersection(screen.frame)
            let pixels = CGRect(x: (part.minX - screen.frame.minX) * scale, y: (part.minY - screen.frame.minY) * scale, width: part.width * scale, height: part.height * scale)
            guard let image = image.cropping(to: pixels) else { return nil }
            texts += WindowPicture.texts(in: image, frame: part, isPart: true).map(\.text)
        }
        return texts
    }

    // — Type —

    func type(_ text: String, into line: ScreenLine?, replace: Bool = false, on screen: Screen) async throws {
        try check()
        if screen.isVision { return try await typeUnseen(text, into: line, replace: replace, on: screen) }
        let field = try await field(line, on: screen)
        guard replace || !text.isEmpty else { return }
        func confirm() throws { try confirmFocus(of: field, line, on: screen) }
        var text = text
        if replace {
            try await selectAll()
        } else if !selectedAll {
            try await caretToEnd(field)
            text = Typing.text(text, after: AX.text(AX.value(field, kAXValueAttribute)))
        }
        selectedAll = false
        if text.isEmpty { return try await deleteSelection(confirm) }
        try await paste(text, confirm: confirm)
    }

    /// Gives the line the focus and returns its field; no line = the field that has the focus.
    private func field(_ line: ScreenLine?, on screen: Screen) async throws -> AXUIElement {
        if let line {
            if line.isSecure { throw CommandFailure.passwordField }
            if !line.isEditable { throw CommandFailure.notEditable }
        }
        await remember()
        if let line { try await focus(line, on: screen) }
        guard let field = try focusedField(screen.pid, expected: line) else { throw line == nil ? CommandFailure.notEditable : CommandFailure.notFound(line!.name) }
        return field
    }

    private func confirmFocus(of field: AXUIElement, _ line: ScreenLine?, on screen: Screen) throws {
        guard let now = try focusedField(screen.pid, expected: line), CFEqual(now, field) else { throw CommandFailure.failed("the field lost the focus") }
    }

    private func selectAll() async throws {
        guard let key = KeyPress("cmd+a") else { throw CommandFailure.failed("no key for Select All") }
        send(key)
        try await wait(0.05)
    }

    private func deleteSelection(_ confirm: () throws -> Void) async throws {
        try confirm()
        send(KeyPress(code: 51, flags: []))  // Backspace
        try await wait(0.03)
    }

    /// Without Accessibility there is no field to find or to ask: click its text and replace what it holds, or go on where the last step was.
    private func typeUnseen(_ text: String, into line: ScreenLine?, replace: Bool, on screen: Screen) async throws {
        func confirm() throws {
            guard Self.frontPID() == screen.pid else { throw CommandFailure.covered(line?.name ?? "the app") }
        }
        if let line {
            try await click(line, on: screen)
            try await wait(0.3)
        } else { await remember() }
        if line != nil || replace {
            try confirm()
            try await selectAll()
            typedUnseen = ""
        }
        guard !text.isEmpty else {
            if replace { try await deleteSelection(confirm) }
            return
        }
        let text = Typing.text(text, after: typedUnseen)
        try await paste(text, confirm: confirm)
        typedUnseen = text
    }

    private func focus(_ line: ScreenLine, on screen: Screen) async throws {
        guard try await isStillThere(line, screen.pid), let element = LineFinder.element(of: line, pid: screen.pid) else { throw CommandFailure.notFound(line.name) }
        func hasFocus() -> Bool {
            AX.element(AXUIElementCreateApplication(screen.pid), kAXFocusedUIElementAttribute).map { CFEqual($0, element) } ?? false
        }
        if hasFocus() { return }  // with its text still selected, if a key has done that
        selectedAll = false
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if try await wait(upTo: 0.3, until: hasFocus) { return }
        try await press(at: CGPoint(x: line.frame.midX, y: line.frame.midY), pid: screen.pid, name: line.name)
        _ = try await wait(upTo: 0.5, until: hasFocus)
    }

    /// The focused element of the app in front, only if it is a field that may be typed into (and the expected one).
    private func focusedField(_ pid: pid_t, expected line: ScreenLine?) throws -> AXUIElement? {
        guard Self.frontPID() == pid else { throw CommandFailure.covered(line?.name ?? "the app") }
        guard let focus = AX.element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute),
              let entry = AX.read(focus).flatMap({ ScreenLines.entry($0.node) }) else { return nil }
        if entry.role == "password field" { throw CommandFailure.passwordField }
        guard entry.isEditable else { return nil }
        if let line, entry.role != line.role || entry.name != line.name { return nil }
        return focus
    }

    private func caretToEnd(_ field: AXUIElement) async throws {
        if let count = AX.value(field, kAXNumberOfCharactersAttribute) as? Int {
            var end = CFRange(location: count, length: 0)
            AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &end)!)
            var now = CFRange(location: -1, length: 0)
            if let v = AX.value(field, kAXSelectedTextRangeAttribute), CFGetTypeID(v) == AXValueGetTypeID() { AXValueGetValue(v as! AXValue, .cfRange, &now) }
            if now.location == count, now.length == 0 { return }
        }
        send(KeyPress(code: 125, flags: [.maskCommand, .maskNumericPad, .maskSecondaryFn]))  // Cmd+Down
        try await wait(0.05)
    }

    /// Like dictation's `paste()`, but finished when it returns; `confirm` runs just before Cmd+V.
    private func paste(_ text: String, confirm: () throws -> Void) async throws {
        let (saved, ours) = await MainActor.run {
            let pb = NSPasteboard.general
            let saved = (pb.pasteboardItems ?? []).map { item in item.types.compactMap { type in item.data(forType: type).map { (type, $0) } } }
            pb.put(text, isPrivate: true)
            return (saved, pb.changeCount)
        }
        var failure: Error?
        do {
            try await wait(0.025)
            try confirm()
            send(KeyPress(code: 9, flags: .maskCommand))
            try? await Task.sleep(for: .milliseconds(150))  // the app reads the clipboard now, also when the user stops here
            try check()
        } catch { failure = error }
        await MainActor.run {
            let pb = NSPasteboard.general
            guard pb.changeCount == ours else { return }  // The user copied something meanwhile.
            pb.clearContents()
            let items = saved.map { parts in
                let item = NSPasteboardItem()
                for (type, data) in parts { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { pb.writeObjects(items) }
        }
        if let failure { throw failure }
    }

    // — Copy and paste: the user's own clipboard —

    func copy(_ text: String) async throws {
        try check()
        await MainActor.run {
            NSPasteboard.general.put(text, isPrivate: !keepsTexts())
        }
    }

    func copy(lines: [ScreenLine], on screen: Screen) async throws -> String {
        var texts: [String] = []
        for line in lines {
            try check()
            func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
            let element = screen.isVision ? nil : LineFinder.element(of: line, pid: screen.pid), seen = trimmed(line.value ?? line.name)
            let live = element.flatMap { element in
                [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].lazy.map { trimmed(AX.text(AX.value(element, $0))) }.first { !$0.isEmpty }
            } ?? ""
            texts.append(live.count >= seen.count ? live : seen)
        }
        let text = texts.joined(separator: "\n")
        guard texts.contains(where: { !$0.isEmpty }) else { throw CommandFailure.failed("nothing to copy") }
        try await copy(text)
        return text
    }

    func paste(into line: ScreenLine?, on screen: Screen) async throws {
        try check()
        // Not only texts: the user may have copied a picture or a file.
        guard await MainActor.run(body: { NSPasteboard.general.pasteboardItems?.isEmpty == false }) else { throw CommandFailure.failed("the clipboard is empty") }
        if screen.isVision {
            if let line {
                try await click(line, on: screen)
                try await wait(0.2)
            } else { await remember() }
            try check()
            guard Self.frontPID() == screen.pid else { throw CommandFailure.covered(line?.name ?? "the app") }
        } else {
            let field = try await field(line, on: screen)
            try check()
            try confirmFocus(of: field, line, on: screen)
        }
        send(KeyPress(code: 9, flags: .maskCommand))
        (selectedAll, typedUnseen) = (false, "")
        try await wait(0.15)  // the app reads the clipboard now
    }

    // — Settle —

    /// The front window as far as settling needs it: which one, and its thumbnail or, without Screen Recording, its lines.
    private struct Look {
        var window = "", thumbnail: [UInt8] = [], lines = ""
        var spot: [UInt8] = []  // around the click, much finer: a checkbox or a focus ring is lost in the thumbnail
        func differs(from other: Look) -> Bool {
            func changes(_ a: [UInt8], _ b: [UInt8]) -> Int { zip(a, b).filter { abs(Int($0) - Int($1)) > 12 }.count }
            return window != other.window || lines != other.lines || thumbnail.count != other.thumbnail.count || changes(thumbnail, other.thumbnail) > 8
                || (spot.count == other.spot.count && changes(spot, other.spot) > 12)
        }
    }

    /// `area`: around what the action clicks.
    private func remember(around area: CGRect? = nil) async {
        spotArea = area
        before = await look()
    }

    /// The whole control with a margin, so that a small button that appears at its far end counts too; from 64 x 64 to 400 x 120 points.
    private static func spot(around frame: CGRect) -> CGRect {
        let width = min(max(frame.width + 16, 64), 400), height = min(max(frame.height + 16, 64), 120)
        return CGRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height)
    }

    private func look() async -> Look? {
        guard let pid = Self.frontPID(), let window = AX.window(of: AXUIElementCreateApplication(pid)), let frame = AX.read(window)?.node.frame else { return nil }
        let title = AX.text(AX.value(window, kAXTitleAttribute)), key = "\(pid) \(title) \(frame)"
        let spot = spotArea.map(frame.intersection).flatMap { $0.isNull || $0.width < 1 || $0.height < 1 ? nil : $0 }
        if WindowPicture.isAllowed, let (target, image) = await WindowPicture.picture(pid: pid, title: title, frame: frame, width: { spot == nil ? 480 : min(1280, 2 * $0.frame.width) }) {
            return Look(window: key, thumbnail: Self.gray(image), spot: spot.flatMap { Self.part(of: image, around: $0, in: target.frame) } ?? [])
        }
        var reader = TreeReader(focus: nil, deadline: Date().addingTimeInterval(0.5))
        let lines = reader.read(window).map { ScreenLines.build([$0]).lines } ?? []
        return Look(window: key, lines: lines.map { "\($0.role) \($0.name) \($0.value ?? "") \($0.frame)" }.joined(separator: "\n"))
    }

    /// That area of the window in its picture, fine enough for a small icon and small enough to compare quickly.
    private static func part(of image: CGImage, around area: CGRect, in frame: CGRect) -> [UInt8]? {
        let scale = CGFloat(image.width) / frame.width
        let part = CGRect(x: (area.minX - frame.minX) * scale, y: (area.minY - frame.minY) * scale, width: area.width * scale, height: area.height * scale).integral
        return image.cropping(to: part).map { gray($0, width: min($0.width, 320), height: min($0.height, 120)) }  // cropping stays inside the picture
    }

    private static func gray(_ image: CGImage, width: Int = 96, height: Int = 54) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes { p in
            let context = CGContext(data: p.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            context?.interpolationQuality = .low
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    @discardableResult
    func settle(limit: TimeInterval, hold: TimeInterval = 0.2) async throws -> Settled {
        try check()
        let start = Date(), end = start.addingTimeInterval(limit)
        let first = before
        before = nil
        guard var last = await first != nil ? first : look() else {  // nothing to compare
            try await wait(min(limit, 0.5))
            return Settled(changed: nil, ms: ms(start))
        }
        var changed: Bool?, since = start  // nil as long as no window is seen: it may have closed
        while Date() < end {
            if let now = await look() {
                if now.differs(from: last) {
                    (changed, since, last) = (true, Date(), now)
                    if hold == 0 { break }
                } else if changed == true, Date().timeIntervalSince(since) >= hold { break }
                changed = changed ?? false
            }
            try await wait(0.03)
        }
        return Settled(changed: changed, ms: ms(start))
    }
}
