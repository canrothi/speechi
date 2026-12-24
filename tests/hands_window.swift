// The window for `Speechi --selftest-hands OUT.json PID`: run it, pass its process id. It closes itself after 10 s.
//   swiftc -o "$TMPDIR/hands_window" tests/hands_window.swift
import AppKit

final class Pressed: NSObject {
    let label: NSTextField
    init(_ label: NSTextField) { self.label = label }
    @objc func press(_ sender: NSButton) { label.stringValue = "pressed \(sender.tag)" }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let menu = NSMenu(), edit = NSMenuItem(), editMenu = NSMenu(title: "Edit")  // Cmd+V needs a Paste item
editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
edit.submenu = editMenu
menu.addItem(NSMenuItem())
menu.addItem(edit)
app.mainMenu = menu

let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
window.title = "Speechi hands test"
let subject = NSTextField(string: "Old"), password = NSSecureTextField(string: ""), label = NSTextField(labelWithString: "pressed 0")
subject.setAccessibilityLabel("Subject")
password.setAccessibilityLabel("Password")
let target = Pressed(label)
let buttons = ["Go", "Same", "Same"].enumerated().map { i, title in
    let b = NSButton(title: title, target: target, action: #selector(Pressed.press(_:)))
    b.tag = i + 1
    return b
}
let stack = NSStackView(views: [subject, password, NSStackView(views: buttons), label])
stack.orientation = .vertical
stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
window.contentView = stack
window.center()
window.orderFrontRegardless()
window.makeKey()
DispatchQueue.main.asyncAfter(deadline: .now() + 10) { exit(0) }
app.run()
