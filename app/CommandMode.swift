import AppKit

// Voice command mode: the toggle (Ctrl+Option, unless the Settings say otherwise) and the panel with the live text, the status and the questions.

// ─── Chord ──────────────────────────────────────────────────────────────

/// Decides when two modifier keys count as the toggle. It fires on release, and only for a short, clean press:
/// Ctrl+Option, the standard, is also a prefix in VoiceOver and window managers.
struct CommandChord {
    private enum State { case idle, one, armed(since: TimeInterval), blocked }
    private static let maxHold: TimeInterval = 1
    var keys: NSEvent.ModifierFlags? = [.control, .option] { didSet { state = .idle } }  // nil = there is no toggle
    private var state = State.idle

    /// Feed every modifier change; returns true when the mode should toggle.
    mutating func modifiersChanged(_ flags: NSEvent.ModifierFlags, at time: TimeInterval) -> Bool {
        guard let keys else { return false }
        let held = flags.intersection([.control, .option, .shift, .command, .function])
        var fires = false
        switch state {
        case .idle, .one:
            if held == keys { state = .armed(since: time) }
            else { state = held.isSubset(of: keys) ? .one : .blocked }
        case .armed(let since):
            if held != keys {
                fires = held.isSubset(of: keys) && time - since <= Self.maxHold
                state = .blocked
            }
        case .blocked: break
        }
        if held.isEmpty { state = .idle }
        return fires
    }

    /// A key or mouse button went down.
    mutating func otherInput() {
        if case .idle = state { return }
        state = .blocked
    }
}

// ─── Panel ──────────────────────────────────────────────────────────────

/// Takes the first click although Speechi is not the active app, and draws itself: a standard button is grey in an app that is not active.
private final class AnswerButton: NSButton {
    var fill = NSColor.darkGray
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill(using: isHighlighted ? fill.blended(withFraction: 0.3, of: .black) ?? fill : fill)
        let text = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 18, weight: .semibold), .foregroundColor: NSColor.white])
        text.draw(at: NSPoint(x: bounds.midX - text.size().width / 2, y: bounds.midY - text.size().height / 2))
    }
}

/// Behind an open question: nearly opaque, with an amber glow and an amber border that pulses.
private final class QuestionBG: NSView {
    init(frame: NSRect, glow: CGFloat) {
        super.init(frame: frame)
        wantsLayer = true
        let back = CALayer(), border = CALayer(), amber = NSColor.systemOrange.cgColor
        for l in [back, border] {
            l.frame = bounds.insetBy(dx: glow, dy: glow)
            l.cornerRadius = 16
            layer?.addSublayer(l)
        }
        back.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.12, blue: 0.12, alpha: 0.96).cgColor
        (back.shadowColor, back.shadowOpacity, back.shadowRadius, back.shadowOffset) = (amber, 0.9, glow / 2, .zero)
        (border.borderColor, border.borderWidth) = (amber, 4)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        (pulse.fromValue, pulse.toValue, pulse.duration, pulse.autoreverses, pulse.repeatCount) = (1, 0.35, 0.5, true, .infinity)
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        border.add(pulse, forKey: "pulse")
    }
    required init?(coder: NSCoder) { nil }
}

@MainActor
class CommandPanel: NSObject, CommandUI {
    private static let margin = NSSize(width: 20, height: 10)
    private static let buttonSize = NSSize(width: 110, height: 44)
    private static let font = NSFont.systemFont(ofSize: 20), questionFont = NSFont.boldSystemFont(ofSize: 26)
    private static let questionHeight: CGFloat = 124, glow: CGFloat = 20
    private var panel: NSPanel?
    private var background: NSView?
    private var alert: (view: NSView, normal: NSRect)?  // while a question is open: its background, and the frame of the panel before
    private var label: NSTextField?
    private var requestLabel: NSTextField?  // line 1 while a request is worked on
    private var request = "", lastStatus = ""
    private var answer: CheckedContinuation<Bool, Never>?  // set while a question is open
    private var buttons: [NSButton] = []
    private var escape: Any?
    private var pendingHide: DispatchWorkItem?

    func show(_ text: String) {
        hide()
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
                ?? NSScreen.main else { return }
        let label = NSTextField(wrappingLabelWithString: "two\nlines"), requestLabel = NSTextField(labelWithString: "")
        label.isSelectable = false
        for l in [label, requestLabel] {
            l.font = Self.font
            l.alignment = .center
        }
        requestLabel.textColor = NSColor.white.withAlphaComponent(0.7)
        requestLabel.lineBreakMode = .byTruncatingHead  // keep the newest words
        let w = min(900, screen.frame.width * 0.6)
        let h = Self.height(of: label, width: w - 2 * Self.margin.width) + 2 * Self.margin.height
        let p = NSPanel(
            contentRect: NSRect(x: screen.frame.minX + (screen.frame.width - w) / 2,
                                y: screen.visibleFrame.maxY - 8 - h, width: w, height: h),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = true
        p.appearance = NSAppearance(named: .darkAqua)

        let background = RoundedBG(frame: NSRect(x: 0, y: 0, width: w, height: h))
        self.background = background
        p.contentView?.addSubview(background)
        p.contentView?.addSubview(requestLabel)
        p.contentView?.addSubview(label)
        panel = p
        (self.label, self.requestLabel) = (label, requestLabel)
        notice(text)
        p.orderFrontRegardless()
    }

    // — Text —

    /// What the user says right now. An open question stays, with the speech above it.
    func live(_ text: String, dimmed: Bool) {
        if answer == nil { lay(text, dimmed: dimmed, keepsEnd: true) } else {
            requestLabel?.isHidden = false
            requestLabel?.stringValue = "“\(text)”"
        }
    }

    /// A status that belongs to no request.
    func notice(_ text: String) {
        request = ""
        status(text)
    }

    func working(on request: String) { self.request = request }

    func status(_ text: String) {
        lastStatus = text
        if text.isEmpty { request = "" }
        showStatus()
    }

    /// The status again, also after speech that turned out to be nothing.
    func showStatus() {
        if answer == nil { lay(lastStatus.isEmpty ? "Listening…" : lastStatus, under: request) }
    }

    /// The request on line 1 and `text` on line 2; `text` alone when it needs both lines.
    private func lay(_ text: String, under request: String = "", dimmed: Bool = false, keepsEnd: Bool = false) {
        guard let panel, let label, let requestLabel else { return }
        let isQuestion = alert != nil, glow = isQuestion ? Self.glow : 0
        let area = NSRect(origin: .zero, size: panel.frame.size).insetBy(dx: glow, dy: glow), requestHeight: CGFloat = isQuestion ? 26 : 0
        let width = (buttons.first?.frame.minX ?? area.maxX) - area.minX - 2 * Self.margin.width, twoLines = area.height - 2 * Self.margin.height - requestHeight
        // Too long for two lines: drop words, the oldest of speech and the last of a status.
        var words = text.split(whereSeparator: \.isWhitespace)
        label.stringValue = words.joined(separator: " ")
        while words.count > 1 && Self.height(of: label, width: width) > twoLines {
            words.remove(at: keepsEnd ? 0 : words.count - 1)
            label.stringValue = words.joined(separator: " ") + (keepsEnd ? "" : "…")
        }
        label.textColor = NSColor.white.withAlphaComponent(dimmed ? 0.7 : 1)
        let h = min(twoLines, Self.height(of: label, width: width))
        requestLabel.isHidden = request.isEmpty || (h >= twoLines && !isQuestion)
        requestLabel.stringValue = request
        let x = area.minX + Self.margin.width, top = isQuestion ? requestHeight : h
        requestLabel.frame = NSRect(x: x, y: area.maxY - Self.margin.height - top, width: width, height: top)
        label.frame = NSRect(x: x, y: requestLabel.isHidden ? area.midY - h / 2 : area.minY + Self.margin.height + (isQuestion ? (twoLines - h) / 2 : 0), width: width, height: h)
    }

    // — Question —

    /// The front app stays in front: a click on a button neither activates Speechi nor makes the panel key.
    func ask(_ question: String) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                guard let panel, !Task.isCancelled, self.answer == nil else { return answer.resume(returning: false) }
                self.answer = answer
                NSSound(named: "Glass")?.play()  // the user may look elsewhere during a long task
                standOut(panel)
                buttons = ["Yes", "No"].enumerated().map { i, title in
                    let button = AnswerButton(title: title, target: self, action: #selector(clicked))
                    button.isBordered = false
                    button.fill = i == 0 ? .systemGreen : NSColor(white: 0.3, alpha: 1)
                    button.frame = NSRect(x: panel.frame.width - Self.glow - Self.margin.width - Self.buttonSize.width * CGFloat(2 - i) - (i == 0 ? 10 : 0),
                                          y: (panel.frame.height - Self.buttonSize.height) / 2, width: Self.buttonSize.width, height: Self.buttonSize.height)
                    panel.contentView?.addSubview(button)
                    return button
                }
                lay(question, under: request)
                escape = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    if event.keyCode == 53 { MainActor.assumeIsolated { self?.reply(false) } }
                }
                panel.ignoresMouseEvents = false
            }
        } onCancel: {
            Task { @MainActor in self.reply(false) }
        }
    }

    /// The panel grows downward and gets room for the glow on all sides.
    private func standOut(_ panel: NSPanel) {
        let normal = panel.frame, glow = Self.glow
        panel.setFrame(NSRect(x: normal.minX, y: normal.maxY - Self.questionHeight, width: normal.width, height: Self.questionHeight).insetBy(dx: -glow, dy: -glow), display: true)
        panel.hasShadow = false  // the glow instead
        let view = QuestionBG(frame: NSRect(origin: .zero, size: panel.frame.size), glow: glow)
        panel.contentView?.addSubview(view, positioned: .below, relativeTo: requestLabel)
        background?.isHidden = true
        label?.font = Self.questionFont
        alert = (view, normal)
    }

    private func standBack() {
        guard let alert else { return }
        alert.view.removeFromSuperview()
        background?.isHidden = false
        label?.font = Self.font
        panel?.setFrame(alert.normal, display: true)
        panel?.hasShadow = true
        self.alert = nil
    }

    @objc private func clicked(_ sender: NSButton) { reply(sender.title == "Yes") }

    private func reply(_ yes: Bool) {
        guard let answer else { return }
        self.answer = nil
        panel?.ignoresMouseEvents = true  // first: the confirmed click may be at a point under the panel
        buttons.forEach { $0.removeFromSuperview() }
        buttons = []
        standBack()
        if let escape { NSEvent.removeMonitor(escape) }
        escape = nil
        showStatus()
        answer.resume(returning: yes)
    }

    // — End —

    /// Show one last line for 2.5 s, then hide.
    func close(with text: String) {
        reply(false)
        notice(text)
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        pendingHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    func hide() {
        reply(false)
        pendingHide?.cancel()
        pendingHide = nil
        panel?.orderOut(nil)
        (panel, label, requestLabel, background) = (nil, nil, nil, nil)
    }

    private static func height(of label: NSTextField, width: CGFloat) -> CGFloat {
        label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height
    }
}
