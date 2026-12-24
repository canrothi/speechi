// Run from the repo root:
//   swiftc -o "$TMPDIR/chord_test" tests/command_chord_test.swift app/CommandMode.swift app/SpeechiApp.swift app/ModelPicker.swift app/Setup.swift app/CommandTypes.swift app/CommandEyes.swift app/CommandHands.swift app/CommandRunner.swift app/CommandModels.swift app/Translation.swift app/CommandPlay.swift && "$TMPDIR/chord_test"
import AppKit

private enum Press { case held(NSEvent.ModifierFlags, TimeInterval), input }

@main
@MainActor
struct CommandChordTest {
    static func main() {
        let c: NSEvent.ModifierFlags = .control, o: NSEvent.ModifierFlags = .option, caps: NSEvent.ModifierFlags = .capsLock
        let table: [(name: String, steps: [Press], fires: Int)] = [
            ("Ctrl, Opt, release", [.held(c, 0), .held([c, o], 0.1), .held(c, 0.3), .held([], 0.4)], 1),
            ("Opt, Ctrl, release", [.held(o, 0), .held([c, o], 0.1), .held(c, 0.3), .held([], 0.4)], 1),
            ("both down and up at once", [.held([c, o], 0), .held([], 0.2)], 1),
            ("twice", [.held(c, 0), .held([c, o], 0.1), .held([], 0.3), .held(o, 5), .held([c, o], 5.1), .held([], 5.3)], 2),
            ("Opt tapped again while Ctrl stays down",
             [.held(c, 0), .held([c, o], 0.1), .held(c, 0.2), .held([c, o], 0.3), .held(c, 0.4), .held([], 0.5)], 1),
            ("Shift joins", [.held(c, 0), .held([c, o], 0.1), .held([c, o, .shift], 0.2), .held([c, .shift], 0.3), .held([], 0.4)], 0),
            ("Shift joins and leaves",
             [.held(c, 0), .held([c, o], 0.1), .held([c, o, .shift], 0.2), .held([c, o], 0.3), .held(c, 0.4), .held([], 0.5)], 0),
            ("Ctrl+Shift, Opt added, Shift released",
             [.held(c, 0), .held([c, .shift], 0.1), .held([c, o, .shift], 0.2), .held([c, o], 0.3), .held(c, 0.4), .held([], 0.5)], 0),
            ("Cmd joins", [.held(c, 0), .held([c, o], 0.1), .held([c, o, .command], 0.2), .held([], 0.4)], 0),
            ("Fn joins", [.held(c, 0), .held([c, o], 0.1), .held([c, o, .function], 0.2), .held([], 0.4)], 0),
            ("key or click while held", [.held(c, 0), .held([c, o], 0.1), .input, .held(c, 0.3), .held([], 0.4)], 0),
            ("key while only Ctrl is held", [.held(c, 0), .input, .held([c, o], 0.2), .held([], 0.4)], 0),
            ("key before, nothing held", [.input, .held(c, 0), .held([c, o], 0.1), .held([], 0.3)], 1),
            ("held over 1 s", [.held(c, 0), .held([c, o], 0.1), .held(c, 1.2), .held([], 1.3)], 0),
            ("works again after a cancel",
             [.held(c, 0), .held([c, o], 0.1), .input, .held([], 0.3), .held(c, 1), .held([c, o], 1.1), .held([], 1.3)], 1),
            ("Caps Lock on", [.held([caps, c], 0), .held([caps, c, o], 0.1), .held([caps, c], 0.3), .held(caps, 0.4)], 1),
            ("Ctrl alone", [.held(c, 0), .held([], 0.2)], 0),
        ]
        var failed = 0
        for row in table {
            var chord = CommandChord(), fires = 0
            for step in row.steps {
                switch step {
                case .held(let flags, let time): if chord.modifiersChanged(flags, at: time) { fires += 1 }
                case .input: chord.otherInput()
                }
            }
            if fires != row.fires { failed += 1; print("FAIL \(row.name): fired \(fires), expected \(row.fires)") }
        }
        let cmd: NSEvent.ModifierFlags = .command, s: NSEvent.ModifierFlags = .shift
        let others: [(name: String, keys: NSEvent.ModifierFlags?, held: [NSEvent.ModifierFlags], fires: Int)] = [
            ("another pair", [.shift, .command], [cmd, [cmd, s], s, []], 1),
            ("the old pair no longer", [.shift, .command], [c, [c, o], c, []], 0),
            ("a pair with Fn", [.function, .control], [.function, [.function, c], .function, []], 1),
            ("switched off", nil, [c, [c, o], c, []], 0),
        ]
        for row in others {
            var chord = CommandChord(), fires = 0
            chord.keys = row.keys
            for (i, held) in row.held.enumerated() where chord.modifiersChanged(held, at: 1 + Double(i) / 10) { fires += 1 }
            if fires != row.fires { failed += 1; print("FAIL \(row.name): fired \(fires), expected \(row.fires)") }
        }
        print("\(table.count + others.count - failed)/\(table.count + others.count) chord cases pass")

        // The model of the voice command mode; registered values are never written to disk.
        let settings: [(saved: [String: String], want: String)] = [
            ([:], "claude sonnet low"),
            (["commandModel": "claude-haiku-5-5"], "claude claude-haiku-5-5 low"),  // saved before there were providers
            (["commandModel": "claude-opus-5-5", "commandEffort": "high"], "claude claude-opus-5-5 high"),
            (["commandProvider": "codex", "commandModel": "gpt-6-luna", "commandEffort": "low"], "codex gpt-6-luna low"),
            (["commandProvider": "antigravity", "commandModel": "gemini-helium"], "antigravity gemini-helium low"),
        ]
        for row in settings {
            UserDefaults.standard.setVolatileDomain(row.saved, forName: UserDefaults.registrationDomain)
            let got = ModelUse.command.saved, text = "\(got.provider) \(got.model) \(got.effort)"
            if text != row.want { failed += 1; print("FAIL settings \(row.saved): \(text), expected \(row.want)") }
        }
        let shortcuts: [(saved: [String: String], want: [String])] = [
            ([:], ["Ctrl+Shift", "Opt+Shift", "Ctrl+Opt"]),
            (["shortcut.transcribe": "Fn+Ctrl", "shortcut.translate": "Off", "shortcut.command": "no such keys"], ["Fn+Ctrl", "Off", "Ctrl+Opt"]),
        ]
        for row in shortcuts {
            UserDefaults.standard.setVolatileDomain(row.saved, forName: UserDefaults.registrationDomain)
            let got = Shortcut.allCases.map(\.name)
            if got != row.want { failed += 1; print("FAIL shortcuts \(row.saved): \(got), expected \(row.want)") }
        }
        print("\(settings.count + shortcuts.count) saved settings read")

        // An installation from before the setting must never start to delete recordings.
        let recordings: [(name: String, config: String?, hasJobs: Bool, keeps: Bool)] = [
            ("new installation", nil, false, false),
            ("only recordings there", nil, true, true),
            ("config without the key", "{\"asrLanguage\": \"tr\"}", true, true),
            ("config that cannot be read", "{", false, true),
            ("switched off", "{\"keepRecordings\": false}", true, false),
        ]
        for row in recordings {
            let folder = NSTemporaryDirectory() + "speechi-chord-" + UUID().uuidString, file = folder + "/config.json"
            try? FileManager.default.createDirectory(atPath: folder + (row.hasJobs ? "/jobs" : ""), withIntermediateDirectories: true)
            try? row.config?.write(toFile: file, atomically: true, encoding: .utf8)
            for start in ["first", "second"] {  // the first start writes the config
                let keeps = SpeechiConfig.load(from: file, jobs: folder + "/jobs").keepRecordings
                if keeps != row.keeps { failed += 1; print("FAIL \(row.name), \(start) start: keeps \(keeps)") }
            }
            try? FileManager.default.removeItem(atPath: folder)
        }
        print("\(recordings.count) installations checked for kept recordings")
        exit(failed == 0 ? 0 : 1)
    }
}
