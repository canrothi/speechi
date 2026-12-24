// Run from the repo root:
//   swiftc -o "$TMPDIR/hands_test" tests/command_hands_test.swift app/CommandTypes.swift app/CommandEyes.swift app/CommandHands.swift && "$TMPDIR/hands_test"
import AppKit

private var failed = 0, total = 0
private func expect(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    total += 1
    if !ok { failed += 1; print("FAIL \(name) \(detail())") }
}

private func node(_ role: String, _ name: String = "", value: String = "", sub: String = "", editable: Bool = false, focused: Bool = false, selected: Bool = false, _ children: [AXNode] = []) -> AXNode {
    AXNode(role: role, subrole: sub, name: name, value: value, frame: CGRect(x: 10, y: 10, width: 50, height: 20), isEditable: editable, isFocused: focused, isSelected: selected, children: children)
}

@main
struct CommandHandsTest {
    static func main() {
        // ── App names ──
        let apps: [(names: [String], isRunning: Bool)] = [
            (["Google Chrome"], true), (["Calendar", "Takvim"], false), (["Notes", "Notlar"], true), (["Music", "Müzik"], false), (["Slack"], true),
            (["WhatsApp"], false), (["Steam"], false), (["Visual Studio Code"], false), (["My Code (Beta)"], true), (["System Settings", "Sistem Ayarları"], false),
            (["TextEdit"], false), (["Mail"], false), (["Microsoft Word"], false), (["Microsoft Excel"], false), (["Çizim"], false), (["Photos", "Fotoğraflar"], false),
        ]
        let names: [(String, String?)] = [
            ("Google Chrome", "Google Chrome"), ("chrome", "Google Chrome"), ("Chrome'u", "Google Chrome"), ("Chrome’u", "Google Chrome"), ("CHROME", "Google Chrome"),
            ("Takvim", "Calendar"), ("takvimi", "Calendar"), ("TAKVİMİ", "Calendar"), ("Notları", "Notes"), ("müziği", "Music"), ("Slack'i", "Slack"), ("Slacki", "Slack"),
            ("Slack uygulamasını", "Slack"), ("Slack app", "Slack"), ("What's App", "WhatsApp"), ("WhatsApp'ı", "WhatsApp"), ("Steam'i", "Steam"), ("Stream", "Steam"),
            ("Visual Studio Code", "Visual Studio Code"), ("code", "My Code (Beta)"), ("My Code", "My Code (Beta)"), ("sistem ayarlarını", "System Settings"),
            ("text edit", "TextEdit"), ("Cizim", "Çizim"), ("fotoğrafları", "Photos"), ("Mail'den", "Mail"),
            ("Microsoft", nil), ("company mail", nil), ("Photoshop", nil), ("", nil), ("a", nil), ("kahve", nil),
        ]
        for (spoken, want) in names {
            let got = AppNames.best(spoken, in: apps).map { apps[$0].names[0] }
            expect("app \"\(spoken)\"", got == want, "got \(got ?? "nil")")
        }

        // ── Keys ──
        let keys: [(String, CGKeyCode?, CGEventFlags)] = [
            ("return", 36, []), ("Return", 36, []), ("escape", 53, []), ("tab", 48, []), ("cmd+n", 45, .maskCommand), ("CMD + T", 17, .maskCommand), ("cmd+l", 37, .maskCommand),
            ("cmd+f", 3, .maskCommand), ("cmd+c", 8, .maskCommand), ("cmd+v", 9, .maskCommand), ("cmd+x", 7, .maskCommand), ("up", 126, [.maskNumericPad, .maskSecondaryFn]), ("cmd+q", nil, []), ("cmd+w", 13, .maskCommand), ("cmd+return", 36, .maskCommand), ("ctrl+cmd+q", nil, []), ("delete", 51, []), ("cmd+del", 51, .maskCommand), ("fwddelete", 117, [.maskNumericPad, .maskSecondaryFn]), ("n", 45, []), ("", nil, []),
        ]
        for (text, code, flags) in keys {
            let got = KeyPress(text)
            expect("key \"\(text)\"", got?.code == code && (code == nil || got?.flags == flags))
        }

        // ── Text behind what is there ──
        let joins: [(String, String, String)] = [
            ("müsait miyiz?", "Yanımda", " Yanımda"), ("", "Yanımda", "Yanımda"), ("miyiz? ", "Yanımda", "Yanımda"), ("miyiz?\n", "Yanımda", "Yanımda"),
            ("miyiz?", "\nYanımda", "\nYanımda"), ("miyiz?", "\r\nYanımda", "\r\nYanımda"), ("miyiz?", "a\nb", " a\nb"), ("miyiz?", "", ""), ("miyiz?", " Yanımda", " Yanımda"),
        ]
        for (content, text, want) in joins { expect("text after \(content.debugDescription)", Typing.text(text, after: content) == want) }

        // ── Stop rule ──
        let p = CGPoint(x: 100, y: 100)
        let stops: [(String, [(StopRule.Input, Bool)], Bool)] = [
            ("nothing", [], false), ("user key", [(.button, false)], true), ("our key", [(.button, true)], false),
            ("small movement", [(.moved(CGPoint(x: 104, y: 103)), false)], false), ("slow movement adds up", [(.moved(CGPoint(x: 104, y: 100)), false), (.moved(CGPoint(x: 108, y: 100)), false)], true),
            ("our movement", [(.moved(CGPoint(x: 500, y: 500)), true)], false),
            ("small movement after ours", [(.moved(CGPoint(x: 500, y: 500)), true), (.moved(CGPoint(x: 502, y: 500)), false)], false),
            ("stays stopped", [(.button, false), (.button, true)], true),
        ]
        for (name, inputs, want) in stops {
            var rule = StopRule(pointer: p)
            for (input, ours) in inputs { rule.saw(input, isOurs: ours, at: 0) }
            expect("stop: \(name)", rule.isStopped == want)
        }

        // ── Lines ──
        func lines(_ roots: [AXNode]) -> [String] { ScreenLines.build(roots).lines.map { "\($0.number) \($0.role) \($0.name)" + ($0.value.map { "=" + $0 } ?? "") + ($0.isEditable ? " E" : "") + ($0.isSecure ? " S" : "") + ($0.isSelected ? " *" : "") } }
        let tables: [(String, [AXNode], [String])] = [
            ("button keeps its name, its text is not repeated", [node("AXButton", "Send", [node("AXStaticText", "Send"), node("AXImage", "Send")])], ["1 button Send"]),
            ("empty and decorative nodes go", [node("AXGroup", "", [node("AXImage"), node("AXButton"), node("AXStaticText", "•"), node("AXSplitter", "x")])], ["1 button "]),
            ("native row with a control without a name", [node("AXRow", "", [node("AXButton"), node("AXStaticText", "Reports")])], ["1 row Reports", "2 button "]),
            ("fields", [node("AXTextField", "Subject", value: "Hi", editable: true), node("AXTextArea", editable: true), node("AXTextField", "Password", value: "x", sub: "AXSecureTextField", editable: true)],
             ["1 text field Subject=Hi E", "2 text field = E", "3 password field Password E S"]),
            ("native row is called by its texts", [node("AXRow", "", [node("AXCell", "", [node("AXImage", "folder"), node("AXStaticText", "Reports")]), node("AXCell", "", [node("AXStaticText", "Today")])])], ["1 row Reports, Today"]),
            ("file name field in a row is a text", [node("AXRow", "", [node("AXCell", "", [node("AXTextField", value: "a.txt", editable: true)])])], ["1 row a.txt"]),
            ("file name field with the focus is a field", [node("AXRow", "", [node("AXCell", "", [node("AXTextField", value: "a.txt", editable: true, focused: true)])])], ["1 text field =a.txt E"]),
            ("row with a button keeps its parts", [node("AXRow", "", [node("AXStaticText", "Reports"), node("AXButton", "Share")])], ["1 text Reports", "2 button Share"]),
            ("web row with a name", [node("AXRow", "Elif, Plan, Hello", [node("AXCheckBox", "Select"), node("AXStaticText", "- Hello")])], ["1 row Elif, Plan, Hello", "2 checkbox Select"]),
            ("window buttons go, tab is a tab", [node("AXButton", "zoom", sub: "AXFullScreenButton"), node("AXRadioButton", "Inbox", sub: "AXTabButton")], ["1 tab Inbox"]),
            ("selected tab and native row", [node("AXRadioButton", "Inbox", sub: "AXTabButton", selected: true), node("AXRow", "", selected: true, [node("AXCell", "", [node("AXStaticText", "Wi-Fi")])])], ["1 tab Inbox *", "2 row Wi-Fi *"]),
            ("spaces and private characters", [node("AXButton", "  New \n \u{E001} mail ")], ["1 button New mail"]),
        ]
        for (name, roots, want) in tables { expect("lines: \(name)", lines(roots) == want, "got \(lines(roots))") }
        let long = ScreenLines.build([node("AXButton", String(repeating: "a", count: 300))]).lines[0].name.count
        expect("long name is cut", long == 160, "\(long)")
        let many = (0..<300).map { node("AXStaticText", "text \($0)") } + [node("AXButton", "Send"), node("AXTextField", "Body", editable: true, focused: true)]
        let cut = ScreenLines.build(many)
        expect("cap keeps the controls at the end", cut.lines.count == 250 && cut.lines.suffix(2).map(\.name) == ["Send", "Body"] && cut.lines.last?.number == 250)
        expect("focus", cut.focused?.number == 250 && cut.focused?.name == "Body")
        let far = TreeReader.visible(CGRect(x: 90, y: 0, width: 20, height: 10), in: [CGRect(x: 0, y: 0, width: 100, height: 100)])
        expect("visible part", far == CGRect(x: 90, y: 0, width: 10, height: 10) && TreeReader.visible(CGRect(x: 200, y: 0, width: 5, height: 5), in: [CGRect(x: 0, y: 0, width: 100, height: 100)]) == nil)

        print("\(total - failed)/\(total) eyes and hands cases pass")
        exit(failed == 0 ? 0 : 1)
    }
}
