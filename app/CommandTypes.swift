import CoreGraphics
import Foundation

// Voice command mode: what the runner (decides) and the eyes and hands (touch the system) share.

/// One numbered line of the screen as the model sees it.
struct ScreenLine {
    let number: Int       // 1-based, reading order
    let role: String      // "button", "text field", "text", "link", ...
    let name: String      // visible text or accessibility name
    let value: String?    // current content of a field
    let frame: CGRect     // global screen points, top-left origin
    let isEditable: Bool
    let isSecure: Bool    // password field: never typed into
    let isSelected: Bool  // selected tab, row or list item, checked box
}

/// The front window at one moment.
struct Screen {
    let app: String
    let pid: pid_t
    let window: String
    let lines: [ScreenLine]
    let focused: ScreenLine?  // the text field that has the focus, also when it is not in `lines` (number 0)
    let picture: Data?        // JPEG of the window; nil without Screen Recording permission
    var isVision = false      // Accessibility gives no controls: the lines are texts read from the picture
    var isCut = false         // some elements of the window are not in `lines`: too many, or no time left
    var frame = CGRect.zero   // what the picture shows, global screen points
    var pictureSize = CGSize.zero  // pixels
    var lookTreeMs = 0, lookPictureMs = 0  // what the look took: the controls, then what the picture took longer

    /// Where a pixel of the picture is on the screen; nil outside the picture.
    func point(_ x: Int, _ y: Int) -> CGPoint? {
        guard picture != nil, x >= 0, y >= 0, CGFloat(x) < pictureSize.width, CGFloat(y) < pictureSize.height else { return nil }
        return CGPoint(x: frame.minX + CGFloat(x) * frame.width / pictureSize.width, y: frame.minY + CGFloat(y) * frame.height / pictureSize.height)
    }

    /// Where a point of the screen is in the picture; nil outside it.
    func pixel(of point: CGPoint) -> (x: Int, y: Int)? {
        guard frame.width > 0, frame.height > 0, pictureSize.width > 0, frame.contains(point) else { return nil }
        return (Int((point.x - frame.minX) * pictureSize.width / frame.width), Int((point.y - frame.minY) * pictureSize.height / frame.height))
    }
}

enum Scroll: String { case down, up, left, right, top, bottom }

/// What the mouse does at one place, and the keys held meanwhile.
struct Click: Equatable {
    enum Kind: String { case single, double, triple, right, hover }
    var kind = Kind.single, held: [String] = []

    /// The plan step for it: "cmd double click".
    func step(_ verb: String) -> String {
        kind == .hover ? "hover" : ((held.isEmpty ? [] : [held.joined(separator: "+")]) + (kind == .single ? [] : [kind.rawValue]) + [verb]).joined(separator: " ")
    }
}

/// "Command + Shift + T" is `cmd+shift+t`: one key, the modifiers in a fixed order. Letters, digits and space without cmd, ctrl or option are text in a field.
/// Never cmd+q, whatever else is held: it quits, locks or logs out.
struct KeyCombo {
    static let editing = ["backspace", "forwarddelete", "home", "end"], order = ["cmd", "ctrl", "option", "shift"]
    static let named = ["return", "escape", "tab", "space", "up", "down", "left", "right"] + editing
    let modifiers: [String], key: String
    var name: String { (modifiers + [key]).joined(separator: "+") }
    var isText: Bool { (key == "space" || key.count == 1) && !modifiers.contains { $0 != "shift" } }

    init?(_ text: String) {
        let other = ["enter": "return", "esc": "escape", "command": "cmd", "control": "ctrl", "alt": "option", "opt": "option",
                     "delete": "backspace", "del": "backspace", "bksp": "backspace", "forward_delete": "forwarddelete", "fwddelete": "forwarddelete"]
        var parts = text.lowercased().filter { !$0.isWhitespace }.components(separatedBy: "+").map { other[$0] ?? $0 }
        let key = parts.removeLast()
        guard Set(parts).count == parts.count, parts.allSatisfy(Self.order.contains) else { return nil }
        let isSign = key.count == 1 && key.first!.isASCII && (key.first!.isLetter || key.first!.isNumber)
        guard Self.named.contains(key) || isSign else { return nil }
        if key == "q", parts.contains("cmd") { return nil }
        (self.modifiers, self.key) = (Self.order.filter(parts.contains), key)
    }
}

enum CommandFailure: Error {
    case notFound(String)     // the target is not on the screen any more, or matches several lines
    case covered(String)      // another app's window is on top at that point
    case notEditable
    case passwordField
    case stoppedByUser        // Esc, a key press or a mouse movement of the user
    case failed(String)
}

/// How a wait for the window ended. `changed` nil = there was nothing to compare.
struct Settled { var changed: Bool?, ms = 0 }

protocol CommandEyes {
    func look() async throws -> Screen
    /// The app in front and the title of its window, as in `Screen`, without reading the rest; nil without a window.
    func front() async -> (pid: pid_t, window: String)?
    /// Accessibility name of whatever is under the point, for the risk check just before a click.
    func name(at point: CGPoint) async -> String?
}

protocol CommandHands {
    /// Start watching for Esc, key presses and mouse movement of the user; every call below then throws `stoppedByUser`.
    /// `afterAnswer`: the hand that just clicked Yes may go on moving for a second.
    func beginTask(afterAnswer: Bool)
    func endTask()
    func open(app: String) async throws
    func open(url: URL) async throws
    /// The name of the installed or running app that is meant; nil when none or several fit.
    func knownApp(_ spoken: String) async -> String?
    /// The running app that is meant, with all its names; nil when none or several fit, and for apps that are never quit.
    func runningApp(_ spoken: String) async -> [String]?
    /// Asks the app to quit, never forces it; throws when it is still there after 3 seconds.
    func quit(app: String) async throws
    func click(_ line: ScreenLine, on screen: Screen, _ click: Click) async throws
    /// Clicks a point of the picture, if the window still looks the same there; `name` is only for messages.
    func click(at point: CGPoint, name: String, on screen: Screen, _ click: Click) async throws
    /// Presses the mouse button at the first point, moves through all of them, in straight lines or as one smooth line, and releases it at the last.
    func drag(_ points: [CGPoint], isCurve: Bool, held: [String], name: String, on screen: Screen) async throws
    /// Scrolls at the line, or in the middle of the window; no screen = the window in front. False when nothing moved.
    func scroll(_ way: Scroll, at line: ScreenLine?, on screen: Screen?) async throws -> Bool
    /// Appends to the field, or with `replace` puts the text in the place of all it holds ("" empties it); `nil` = the field that has the focus now.
    func type(_ text: String, into line: ScreenLine?, replace: Bool, on screen: Screen) async throws
    /// Puts the text on the clipboard, where it stays.
    func copy(_ text: String) async throws
    /// The same with the whole text of these lines, also what was cut off in them; returns it.
    func copy(lines: [ScreenLine], on screen: Screen) async throws -> String
    /// Pastes what is on the clipboard into the field; `nil` = the field that has the focus now.
    func paste(into line: ScreenLine?, on screen: Screen) async throws
    /// `seconds`: how long the key stays down; 0 = a normal press.
    func press(_ key: String, for seconds: TimeInterval) async throws
    func wait(_ seconds: TimeInterval) async throws
    /// Wait until the window has changed and then stayed the same for `hold` seconds, at most `limit` seconds. `hold` 0 = the first change is enough.
    func settle(limit: TimeInterval, hold: TimeInterval) async throws -> Settled
}

/// What playing a game (`GamePlay`) needs from the hands.
protocol PlayHands {
    /// Gives a new picture of the window at every call; nil when there is none.
    func camera(on screen: Screen, width: CGFloat) async -> @Sendable () async -> Data?
    /// Throws when the user has touched the Mac or another app is in front.
    func check(inFront pid: pid_t) throws
    /// Also "shift".
    func key(_ key: String, isDown: Bool)

    /// Where the pointer is, global points.
    var pointer: CGPoint { get }
    func move(to point: CGPoint, dragging button: PlayButton?)
    func button(_ button: PlayButton, isDown: Bool, at point: CGPoint)
    /// One turn of the wheel where the pointer is.
    func wheel(up: Bool)
    /// What a mouse order would reach there now. Can take a while: not on the main thread.
    func place(_ point: CGPoint, on screen: Screen) async -> PlayPlace
    /// The texts that are close to these points now, read from new pictures; nil when there is no picture.
    func texts(around points: [CGPoint], on screen: Screen) async -> [String]?
}

/// A mouse button, by its name as a key of `hold`.
enum PlayButton: String { case left = "mouse", right = "rightmouse" }
/// `covered` = outside the window, or another one is on top; `moved` = the window is not where it was at the start.
enum PlayPlace { case free, covered, moved }
