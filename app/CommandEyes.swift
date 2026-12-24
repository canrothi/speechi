import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision

// Voice command mode, the eyes: reads the front window through Accessibility; Vision only where that gives nothing.

// ─── Lines (pure) ───────────────────────────────────────────────────────

/// One Accessibility element with the parts of it that matter; `children` are already limited to what can be visible.
struct AXNode {
    var role = ""
    var subrole = ""
    var name = ""
    var value = ""
    var frame = CGRect.zero   // the visible part, global points, top-left origin
    var isEditable = false
    var isFocused = false
    var isSelected = false
    var children: [AXNode] = []
}

enum ScreenLines {
    static let maxLines = 250, maxName = 160, maxValue = 500

    /// The word the planner sees; nil for elements that are only structure.
    static func word(role: String, subrole: String) -> String? {
        switch (role, subrole) {
        case (_, "AXCloseButton"), (_, "AXMinimizeButton"), (_, "AXZoomButton"), (_, "AXFullScreenButton"): return nil
        case (_, "AXSecureTextField"): return "password field"
        case (_, "AXSearchField"): return "search field"
        case (_, "AXTabButton"): return "tab"
        case (_, "AXSwitch"), (_, "AXToggle"): return "switch"
        case (_, "AXApplicationDialog"), (_, "AXApplicationAlertDialog"), (_, "AXWebDialog"): return "dialog"
        default: break
        }
        return [
            "AXTextField": "text field", "AXTextArea": "text field", "AXComboBox": "text field",
            "AXButton": "button", "AXDisclosureTriangle": "button", "AXColorWell": "button",
            "AXPopUpButton": "pop-up button", "AXMenuButton": "pop-up button",
            "AXLink": "link", "AXCheckBox": "checkbox", "AXRadioButton": "radio button", "AXSlider": "slider",
            "AXMenuItem": "menu item", "AXMenuBarItem": "menu item", "AXRow": "row", "AXCell": "cell",
            "AXHeading": "heading", "AXImage": "image", "AXStaticText": "text", "AXGroup": "group",
            "AXSheet": "dialog", "AXPopover": "dialog", "AXMenu": "menu", "AXTab": "tab", "AXListItem": "option",
        ][role]
    }

    static func isField(_ role: String) -> Bool { role.hasSuffix("field") }

    /// What opens on top of the rest of a window, also when it stands at the very end of a web page.
    private static let popups = Set(["AXApplicationDialog", "AXApplicationAlertDialog", "AXWebDialog", "AXPopover", "AXSheet", "AXMenu", "AXMenuListPopup"])
    /// Roles that say what is there, not what to click.
    private static let passive = Set(["text", "image", "group", "heading", "cell", "row", "dialog", "menu"])
    /// Roles worth a line without any name, when they are as large as an icon.
    private static let clickable = Set(["button", "pop-up button", "checkbox", "radio button", "switch", "tab", "menu item", "option"])

    static func clean(_ text: String, max: Int) -> String {
        String(text.prefix(4 * max).split { $0.isWhitespace || $0.unicodeScalars.allSatisfy { (0xE000...0xF8FF).contains($0.value) } }
            .joined(separator: " ").prefix(max))
    }

    /// Tree order, as the planning test had it: it keeps the parts of a dialog or sidebar together. `popups`: open menus and dialogs outside the window's tree.
    static func build(_ roots: [AXNode], popups: [AXNode] = []) -> (lines: [ScreenLine], focused: ScreenLine?, isCut: Bool) {
        var found: [Entry] = []
        for root in roots { collect(root, inside: [], into: &found) }
        for root in popups { collect(root, inside: [], inPopup: true, into: &found) }
        let isCut = found.count > maxLines
        if isCut { found = shortened(found) }
        var focused: ScreenLine?
        let lines = found.enumerated().map { i, entry in
            let line = entry.line(number: i + 1)
            if entry.isFocused { focused = line }
            return line
        }
        return (lines, focused, isCut)
    }

    struct Entry {
        var role: String, name: String, value: String?, frame: CGRect, isEditable: Bool, isFocused: Bool, isSelected = false, inPopup = false
        func line(number: Int) -> ScreenLine {
            ScreenLine(number: number, role: role, name: name, value: value, frame: frame,
                       isEditable: isEditable, isSecure: role == "password field", isSelected: isSelected)
        }
    }

    static func entry(_ node: AXNode) -> Entry? {
        guard let role = word(role: node.role, subrole: node.subrole) else { return nil }
        let field = isField(role)
        return Entry(role: role, name: clean(node.name, max: maxName),
                     value: field && role != "password field" ? clean(node.value, max: maxValue) : nil,
                     frame: node.frame, isEditable: field && node.isEditable, isFocused: field && node.isFocused, isSelected: !field && node.isSelected)
    }

    private static func collect(_ node: AXNode, inside: [String], inRow: Bool = false, inPopup: Bool = false, into found: inout [Entry]) {
        let start = found.count
        var inside = inside, pending: Entry?
        let inRow = inRow || node.role == "AXRow" || node.role == "AXCell"
        let inPopup = inPopup || popups.contains(node.role) || popups.contains(node.subrole)
        if var entry = entry(node), node.frame.width > 2, node.frame.height > 2 {
            // File names and other cell texts of native tables are nameless "fields": texts, until they have the focus.
            if inRow, isField(entry.role), !entry.isFocused, entry.name.isEmpty, let value = entry.value, !value.isEmpty {
                entry = Entry(role: "text", name: clean(value, max: maxName), value: nil, frame: entry.frame, isEditable: false, isFocused: false)
            }
            entry.inPopup = inPopup
            let decorative = ["text", "image", "group", "cell"].contains(entry.role)
            if isField(entry.role) || (!entry.name.isEmpty && (!decorative || hasWord(entry.name))) {
                // A text or icon that only repeats the name of the control around it is no line of its own.
                let bare = entry.name.hasPrefix("- ") ? String(entry.name.dropFirst(2)) : entry.name
                if !(decorative && inside.contains { $0.contains(bare) }) { found.append(entry) }
                if entry.role != "text" { inside += [entry.name, entry.value ?? ""] }
            } else if !decorative, entry.role != "dialog", entry.role != "menu" { pending = entry }
        }
        for child in node.children { collect(child, inside: inside, inRow: inRow, inPopup: inPopup, into: &found) }
        guard var entry = pending else { return }
        if found.count == start {
            if clickable.contains(entry.role), (8...120).contains(entry.frame.width), (8...120).contains(entry.frame.height) { found.append(entry) }
            return
        }
        // A control without a name (native table rows, some links) is called by the texts in it, when it holds nothing else but controls without a name.
        let unnamed = found[start...].filter { $0.name.isEmpty && clickable.contains($0.role) }, parts = found[start...].filter { !$0.name.isEmpty || !clickable.contains($0.role) }
        if !parts.isEmpty, parts.allSatisfy({ ["text", "image", "cell"].contains($0.role) }) {
            let texts = parts.filter { $0.role != "image" }
            entry.name = clean((texts.isEmpty ? parts : texts).map(\.name).joined(separator: ", "), max: maxName)
            found.replaceSubrange(start..., with: [entry] + unnamed)
        }
    }

    private static func hasWord(_ s: String) -> Bool { s.contains { $0.isLetter || $0.isNumber } }

    /// Too many lines: plain texts go first, then other controls, then fields, from the end; the focused field and what is open on top of the window stay.
    private static func shortened(_ all: [Entry]) -> [Entry] {
        func rank(_ e: Entry) -> Int { e.isFocused || e.inPopup ? 0 : isField(e.role) ? 1 : passive.contains(e.role) ? 3 : 2 }
        let keep = all.indices.sorted { (rank(all[$0]), $0) < (rank(all[$1]), $1) }.prefix(maxLines)
        return keep.sorted().map { all[$0] }
    }
}

// ─── Accessibility access ───────────────────────────────────────────────

enum AX {
    static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &out) == .success ? out : nil
    }
    static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? { asElement(value(element, attribute)) }
    static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] { asElements(value(element, attribute)) }
    static func asElement(_ v: CFTypeRef?) -> AXUIElement? {
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func asElements(_ v: CFTypeRef?) -> [AXUIElement] { (v as? [AnyObject])?.compactMap { asElement($0) } ?? [] }
    static func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success && settable.boolValue
    }
    static func window(of app: AXUIElement) -> AXUIElement? {
        element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute) ?? elements(app, kAXWindowsAttribute).first
    }
    static func pid(_ element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid
    }
    /// What is under the point: in that app, or in any app.
    static func hit(_ pid: pid_t?, _ point: CGPoint) -> AXUIElement? {
        var out: AXUIElement?
        return AXUIElementCopyElementAtPosition(pid.map(AXUIElementCreateApplication) ?? AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &out) == .success ? out : nil
    }
    /// The element itself, then its parents.
    static func ancestors(of element: AXUIElement, max: Int) -> [AXUIElement] {
        var out = [element]
        while out.count < max, let parent = AX.element(out.last!, kAXParentAttribute) { out.append(parent) }
        return out
    }
    static func text(_ v: CFTypeRef?) -> String { (v as? String) ?? (v as? NSAttributedString)?.string ?? "" }

    private static let attributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        kAXPlaceholderValueAttribute, kAXHelpAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute,
        kAXChildrenAttribute, kAXSelectedAttribute,
    ] as CFArray

    /// The element in one round trip; its children come separately because not all of them are wanted.
    static func read(_ element: AXUIElement) -> (node: AXNode, children: [AXUIElement])? {
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, [], &out) == .success, let v = out as [AnyObject]?, v.count == 12 else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        if CFGetTypeID(v[7]) == AXValueGetTypeID() { AXValueGetValue(v[7] as! AXValue, .cgPoint, &origin) }
        if CFGetTypeID(v[8]) == AXValueGetTypeID() { AXValueGetValue(v[8] as! AXValue, .cgSize, &size) }
        var node = AXNode(role: text(v[0]), subrole: text(v[1]), frame: CGRect(origin: origin, size: size))
        // Tabs, checkboxes and radio buttons say it with their value.
        node.isSelected = v[11] as? Bool == true || ([kAXCheckBoxRole, kAXRadioButtonRole].contains(node.role) && v[4] as? Int == 1)
        let isText = node.role == kAXStaticTextRole
        let names = isText ? [v[4], v[2], v[3]] : [v[2], v[3], v[5], v[6]]
        node.name = names.lazy.map { text($0) }.first { $0.contains { !$0.isWhitespace } } ?? ""
        if let role = ScreenLines.word(role: node.role, subrole: node.subrole), ScreenLines.isField(role) {
            if role != "password field" { node.value = text(v[4]) }
            node.isEditable = (v[9] as? Bool) != false && (isSettable(element, kAXValueAttribute) || isSettable(element, kAXSelectedTextRangeAttribute))
            if node.name.isEmpty, let title = AX.element(element, kAXTitleUIElementAttribute) {
                node.name = [kAXValueAttribute, kAXTitleAttribute].lazy.map { text(value(title, $0)) }.first { !$0.isEmpty } ?? ""
            }
        }
        return (node, asElements(v[10]))
    }
}

// ─── Tree reading ───────────────────────────────────────────────────────

/// Reads a part of the Accessibility tree, only what can be visible, until the deadline.
struct TreeReader {
    let focus: AXUIElement?
    let deadline: Date
    var nodes = 0, webNodes = 0, cut = false

    static func displays() -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        return ids.prefix(Int(n)).map(CGDisplayBounds)
    }

    /// The largest part of the frame inside the visible areas.
    static func visible(_ frame: CGRect, in areas: [CGRect]) -> CGRect? {
        areas.map { $0.intersection(frame) }.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }.max { $0.width * $0.height < $1.width * $1.height }
    }

    /// Long native tables list every row as a child: only the visible ones, where the table tells them.
    static func visibleChildren(of element: AXUIElement, _ node: AXNode, _ children: [AXUIElement]) -> [AXUIElement] {
        guard [kAXTableRole, kAXOutlineRole, kAXListRole].contains(node.role) else { return children }
        return [kAXVisibleRowsAttribute, kAXVisibleChildrenAttribute].lazy.map { AX.elements(element, $0) }.first { !$0.isEmpty } ?? children
    }

    mutating func read(_ element: AXUIElement, clip: [CGRect] = displays(), inWeb: Bool = false, depth: Int = 0) -> AXNode? {
        guard depth < 120 else { return nil }
        guard Date() < deadline else { cut = true; return nil }
        guard var (node, children) = AX.read(element) else { return nil }
        nodes += 1
        if inWeb { webNodes += 1 }
        var clip = clip
        if node.frame.width > 0, node.frame.height > 0 {
            guard let part = Self.visible(node.frame, in: clip) else { return nil }
            node.frame = part
            if [kAXScrollAreaRole, kAXWindowRole, kAXSheetRole].contains(node.role) { clip = [part] }
        }
        if let focus, CFEqual(focus, element) { node.isFocused = true }
        children = Self.visibleChildren(of: element, node, children)
        for child in children {
            if let child = read(child, clip: clip, inWeb: inWeb || node.role == "AXWebArea", depth: depth + 1) { node.children.append(child) }
        }
        return node
    }
}

// ─── Window picture ─────────────────────────────────────────────────────

enum WindowPicture {
    static var isAllowed: Bool { CGPreflightScreenCaptureAccess() }

    private static let lock = NSLock(), lifetime: TimeInterval = 2
    private static var found: (key: String, window: SCWindow, at: Date)?  // under `lock`

    /// The window and its picture, each step within the limit. Finding a window takes longer than its picture, so the last one found is used again for a moment;
    /// not for a check whether a window has moved: its frame is the one from then.
    static func picture(pid: pid_t, title: String, frame: CGRect, limit: TimeInterval = 2, width: @escaping (SCWindow) -> CGFloat) async -> (window: SCWindow, image: CGImage)? {
        let key = "\(pid) \(title) \(frame)"
        if let last = lock.withLock({ found }), last.key == key, Date().timeIntervalSince(last.at) < lifetime,
           let image = await within(limit, { await capture(last.window, width: width(last.window)) }) { return (last.window, image) }
        guard let window = await within(limit, { await window(pid: pid, frame: frame) }) else { return nil }
        guard let image = await within(limit, { await capture(window, width: width(window)) }) else { return nil }
        lock.withLock { found = (key, window, Date()) }
        return (window, image)
    }

    static func within<T>(_ seconds: TimeInterval, _ work: @escaping () async -> T?) async -> T? {
        let (stream, k) = AsyncStream<T?>.makeStream()
        Task { k.yield(await work()) }
        let limit = Task { try? await Task.sleep(for: .seconds(seconds)); k.yield(nil) }
        defer { limit.cancel() }
        for await first in stream { return first }
        return nil
    }

    /// The app's window at that frame, as it is now. Never asks for the permission.
    static func window(pid: pid_t, frame: CGRect) async -> SCWindow? {
        guard isAllowed, let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return nil }
        func distance(_ r: CGRect) -> CGFloat { abs(r.minX - frame.minX) + abs(r.minY - frame.minY) + abs(r.width - frame.width) + abs(r.height - frame.height) }
        return content.windows.filter { $0.owningApplication?.processID == pid && $0.frame.width > 50 && $0.frame.height > 50 }
            .min { distance($0.frame) < distance($1.frame) }
    }

    static func capture(_ window: SCWindow, width: CGFloat) async -> CGImage? {
        let filter = SCContentFilter(desktopIndependentWindow: window), config = SCStreamConfiguration()
        config.width = Int(width)
        config.height = Int(width * window.frame.height / window.frame.width)
        config.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    static func jpeg(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    /// The whole picture plus its overlapping halves: one pass alone drops most text of sparse two-column windows. Frames are global points.
    /// `isPart`: a small part of a window, where one pass is enough.
    static func texts(in image: CGImage, frame: CGRect, isPart: Bool = false) -> [(text: String, frame: CGRect)] {
        var all: [(text: String, frame: CGRect)] = []
        let w = CGFloat(image.width), h = CGFloat(image.height)
        for (x, width) in [(0, 1), (0, 0.58), (0.42, 0.58)].prefix(isPart ? 1 : 3) as ArraySlice<(CGFloat, CGFloat)> {
            guard let part = image.cropping(to: CGRect(x: x * w, y: 0, width: width * w, height: h)) else { continue }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.recognitionLanguages = ["en-US", "tr-TR"]
            try? VNImageRequestHandler(cgImage: part).perform([request])
            for found in request.results ?? [] {
                guard let text = found.topCandidates(1).first?.string else { continue }
                let b = found.boundingBox
                if width < 1, (x == 0 && b.maxX > 0.985) || (x > 0 && b.minX < 0.015) { continue }  // cut in two by the crop
                all.append((text, CGRect(x: frame.minX + (x + b.minX * width) * frame.width, y: frame.minY + (1 - b.maxY) * frame.height,
                                         width: b.width * width * frame.width, height: b.height * frame.height)))
            }
        }
        func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
        var keep: [(text: String, frame: CGRect)] = []
        for item in all.sorted(by: { $0.text.count > $1.text.count })
        where !keep.contains(where: { area($0.frame.intersection(item.frame)) > 0.3 * min(area($0.frame), area(item.frame)) }) { keep.append(item) }
        return keep.sorted { abs($0.frame.midY - $1.frame.midY) > 6 ? $0.frame.midY < $1.frame.midY : $0.frame.minX < $1.frame.minX }
    }
}

// ─── Eyes ───────────────────────────────────────────────────────────────

final class AccessibilityEyes: CommandEyes, @unchecked Sendable {
    /// What the last look took; for the diagnostic only. `pictureMs`: what the picture took longer than the tree.
    struct Report { var nodes = 0, webNodes = 0, cut = false, wakeMs = 0, treeMs = 0, pictureMs = 0, vision = false }
    private(set) var report = Report()

    private static let treeLimit: TimeInterval = 1.1, pictureLimit: TimeInterval = 0.4
    private static let wakeLimit: TimeInterval = 4  // Chromium waits about 2 s before it builds its web tree
    private static let pictureWidth: CGFloat = 1280
    private let queue = DispatchQueue(label: "speechi.command.eyes", qos: .userInitiated)
    private var woken: [pid_t: (attribute: String, at: Date)] = [:]  // on `queue`

    func look() async throws -> Screen {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return Screen(app: "none", pid: 0, window: "no window is open", lines: [], focused: nil, picture: nil)
        }
        return try await look(at: app)
    }

    func front() async -> (pid: pid_t, window: String)? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return await onQueue { self.window(pid).map { (pid, AX.text(AX.value($0, kAXTitleAttribute))) } }
    }

    func look(at app: NSRunningApplication) async throws -> Screen {
        guard app.bundleIdentifier != Bundle.main.bundleIdentifier else { throw CommandFailure.failed("Speechi itself is in front") }
        guard AXIsProcessTrusted() else { throw CommandFailure.failed("no Accessibility permission") }
        let began = Date()
        var start = began, report = Report()
        let pid = app.processIdentifier
        try Task.checkCancellation()
        prepare(app)
        // Without a window there is nothing to see, but an app can still be opened.
        let empty = Screen(app: app.localizedName ?? "", pid: pid, window: "no window is open", lines: [], focused: nil, picture: nil)
        guard let head = await onQueue({ self.window(pid).map(self.head) }) else { return empty }
        async let early = Self.picture(of: head, pid)  // while the tree is read
        guard var tree = await onQueue({ self.readTree(pid) }) else { return empty }
        try Task.checkCancellation()  // nothing is woken any more once the mode is off
        if Self.isPoor(tree.lines) { await onQueue { self.wakeChrome(pid) } }
        while tree.reader.webNodes < 3, let wake = await onQueue({ self.woken[pid] }), Date().timeIntervalSince(wake.at) < Self.wakeLimit {
            try await Task.sleep(for: .milliseconds(100))
            report.wakeMs = ms(start)
            let next = Date()
            guard let again = await onQueue({ self.readTree(pid) }) else { return empty }
            tree = again
            if tree.reader.webNodes >= 3 { start = next }
        }
        (report.nodes, report.webNodes, report.cut) = (tree.reader.nodes, tree.reader.webNodes, tree.reader.cut)
        report.treeMs = ms(start)
        let treeMs = ms(began)  // with the time that waking took

        start = Date()
        var found = await early, picture = found?.image
        if report.wakeMs > 0 || tree.head != head {  // it shows what was there before
            found = await Self.picture(of: tree.head, pid)
            picture = found?.image
        }
        if let window = found?.window, Self.isPoor(tree.lines),
           let image = await WindowPicture.within(Self.pictureLimit, { await WindowPicture.capture(window, width: 2 * window.frame.width) }) {
            report.vision = true
            for (text, frame) in await onQueue({ WindowPicture.texts(in: image, frame: window.frame) }).prefix(ScreenLines.maxLines - tree.lines.count) {
                tree.lines.append(ScreenLine(number: tree.lines.count + 1, role: "text", name: ScreenLines.clean(text, max: ScreenLines.maxName),
                                             value: nil, frame: frame, isEditable: false, isSecure: false, isSelected: false))
            }
            picture = await WindowPicture.within(Self.pictureLimit, { await WindowPicture.capture(window, width: Self.pictureWidth) }) ?? picture
        }
        report.pictureMs = ms(start)
        self.report = report
        return Screen(app: app.localizedName ?? "", pid: pid, window: tree.head.title, lines: tree.lines, focused: tree.focused, picture: picture.flatMap(WindowPicture.jpeg),
                      isVision: report.vision && tree.focused == nil, isCut: tree.isCut, frame: found?.window.frame ?? tree.head.frame,
                      pictureSize: picture.map { CGSize(width: $0.width, height: $0.height) } ?? .zero, lookTreeMs: treeMs, lookPictureMs: report.pictureMs)
    }

    private static func picture(of head: Head, _ pid: pid_t) async -> (window: SCWindow, image: CGImage)? {
        await WindowPicture.picture(pid: pid, title: head.title, frame: head.frame, limit: pictureLimit) { min(pictureWidth, 2 * $0.frame.width) }
    }

    func name(at point: CGPoint) async -> String? {
        await onQueue {
            guard let pid = TopWindow.owner(at: point), let hit = AX.hit(pid, point) else { return nil }
            let entries = AX.ancestors(of: hit, max: 8).compactMap { AX.read($0).flatMap { ScreenLines.entry($0.node) } }.filter { !$0.name.isEmpty }
            return (entries.first { !["text", "image", "group", "cell", "heading", "dialog", "menu"].contains($0.role) } ?? entries.first)?.name
        }
    }

    // — Waking web content —

    /// Chromium apps build the tree of their web content only on request, about 2 s later. Call this early (mode on, app opened) to hide the wait.
    func prepare(_ app: NSRunningApplication) {
        let pid = app.processIdentifier, isBrowser = Self.isBrowser(app)
        queue.async {
            guard self.woken[pid] == nil, AXIsProcessTrusted() else { return }
            let electron = "AXManualAccessibility"
            if AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), electron as CFString, kCFBooleanTrue) == .success {
                self.woken[pid] = (electron, Date())
            } else if isBrowser { self.wakeChrome(pid) }
        }
    }

    /// For browsers and for apps whose tree gives almost nothing; native apps know the attribute too but do not need it.
    private func wakeChrome(_ pid: pid_t) {
        let element = AXUIElementCreateApplication(pid), chrome = "AXEnhancedUserInterface"
        guard woken[pid] == nil, AX.value(element, chrome) as? Bool == false else { return }
        AXUIElementSetAttributeValue(element, chrome as CFString, kCFBooleanTrue)  // Chrome answers "not implemented" and does it anyway
        woken[pid] = (chrome, Date())
    }

    private static func isPoor(_ lines: [ScreenLine]) -> Bool {
        lines.filter { !$0.name.isEmpty || ScreenLines.isField($0.role) }.count < 5 && !lines.contains { $0.isEditable }
    }

    /// Switch the web trees off again (mode off).
    func release() {
        queue.sync {
            for (pid, wake) in woken { AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), wake.attribute as CFString, kCFBooleanFalse) }
            woken = [:]
        }
    }

    private static func isBrowser(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL?.standardizedFileURL else { return false }
        return NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://example.com")!).contains { $0.standardizedFileURL == url }
    }

    // — Tree —

    private struct Head: Equatable { let title: String, frame: CGRect }
    private struct Tree { let head: Head; var lines: [ScreenLine] = [], focused: ScreenLine? = nil, isCut = false, reader: TreeReader }

    private func window(_ pid: pid_t) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        return AX.window(of: AXUIElementCreateApplication(pid))
    }

    private func head(_ window: AXUIElement) -> Head { Head(title: AX.text(AX.value(window, kAXTitleAttribute)), frame: AX.read(window)?.node.frame ?? .zero) }

    /// `nil` = the app has no window.
    private func readTree(_ pid: pid_t) -> Tree? {
        let app = AXUIElementCreateApplication(pid)
        guard let window = window(pid) else { return nil }
        let focus = AX.element(app, kAXFocusedUIElementAttribute)
        var reader = TreeReader(focus: focus, deadline: Date().addingTimeInterval(Self.treeLimit))
        let root = reader.read(window), popups = extras(app, window).compactMap { reader.read($0) }
        var tree = Tree(head: head(window), reader: reader)
        (tree.lines, tree.focused, tree.isCut) = ScreenLines.build([root].compactMap { $0 }, popups: popups)
        if reader.cut { tree.isCut = true }
        if tree.focused == nil, let focus, let (node, _) = AX.read(focus), var entry = ScreenLines.entry(node), ScreenLines.isField(entry.role) {
            entry.isFocused = true
            tree.focused = entry.line(number: 0)
        }
        return tree
    }

    /// Open menus, popovers and dialogs that are windows of their own.
    private func extras(_ app: AXUIElement, _ window: AXUIElement) -> [AXUIElement] {
        var out: [AXUIElement] = []
        for child in AX.elements(app, kAXChildrenAttribute) where !CFEqual(child, window) {
            let role = AX.text(AX.value(child, kAXRoleAttribute)), subrole = AX.text(AX.value(child, kAXSubroleAttribute))
            if role == kAXMenuBarRole {
                out += AX.elements(child, kAXSelectedChildrenAttribute)
            } else if role == kAXMenuRole || role == kAXPopoverRole || (role == kAXWindowRole && subrole != kAXStandardWindowSubrole) {
                out.append(child)
            }
        }
        return out
    }

    private func onQueue<T>(_ work: @escaping () -> T) async -> T {
        await withUnsafeContinuation { k in queue.async { k.resume(returning: work()) } }
    }
}

/// Which app a mouse click at a point would reach; Speechi's own panel does not count.
enum TopWindow {
    static func owner(at point: CGPoint) -> pid_t? {
        let own = Set(NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").map(\.processIdentifier) + [getpid()])
        let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
        let displays = TreeReader.displays()
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in windows {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, !own.contains(pid), (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: dict), bounds.contains(point) else { continue }
            // The Dock always has a transparent window over the whole display, and the pointer is a window too.
            if pid == dock && displays.contains(bounds) || (w[kCGWindowLayer as String] as? Int ?? 0) >= Int(CGWindowLevelForKey(.cursorWindow)) { continue }
            // What the Dock really draws shows up in the hit test.
            if let dock, let hit = AX.hit(nil, point), AX.pid(hit) == dock { return dock }
            return pid
        }
        return nil
    }
}

func ms(_ since: Date) -> Int { Int(Date().timeIntervalSince(since) * 1000) }
