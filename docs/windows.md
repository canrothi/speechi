# Notes for a Windows version

Nothing here has been tried on Windows. What the Mac version does is read from its code. Everything marked **Idea** is a suggestion, not a result.

## What can be used again

| Part | Where | What to know |
|---|---|---|
| Protocol between app and engine | [protocol.md](protocol.md) | Lines of JSON over stdin and stdout; nothing in it belongs to the Mac. |
| Engine | `engine/speechi_engine.py` | Python: recording, jobs, retry, downloads. A few places need work, see below. |
| Finding the pauses | `Segmenter` in the engine | Only numpy. Its tests come with it. |
| Speech recognition | `engine/speechi_whisper.c`, whisper.cpp | The C code has three functions. whisper.cpp has other backends than Metal. The model files are the same. |
| Speech recognition, small | [TinyASR](https://github.com/dkaraush/tinyasr), class `TinyASR` in the engine | Rust without dependencies, with a C API; runs on the CPU. It is GPL-3.0-or-later: an app with it inside has to be given out under the GPL. Without it, MIT is enough. |
| Prompts and step language of command mode | `CommandPrompt`, `Step` in `app/CommandRunner.swift` | Text and rules. The prompt speaks of a Mac and of Mac shortcuts, so it needs changes and new tests. |
| Rules of command mode | `Risk`, `Dictation`, `LineLookup`, `CommandRunner` in the same file | When to ask, whose words are typed, what "click 4 Save" means. Swift, but only with Foundation. |
| Talking to Claude Code, Codex and Antigravity | `app/CommandModels.swift` | The arguments that switch off tools and saving, and the messages. Also only Foundation. |
| Translation | `app/Translation.swift` | The prompt, and one process per translation. Also only Foundation. |
| Tests | `tests/` | `test_speechi_engine.py` runs without a model and a microphone. `command_runner_test.swift` is a table of requests and what must happen: a good specification for a rewrite. |

### Places in the engine that need work

- `NATIVE_LIB` names a `.dylib`. On Windows it is a DLL, and the functions of the C code must be exported.
- `sw_load` gets "use the GPU". That works only when whisper.cpp was built with a GPU backend.
- `fetch_file` puts a symbolic link into the Hugging Face cache. Windows allows that only in developer mode or to an administrator.
- `CommandSession` notices with `os.getppid()` that the app is gone. On Windows that number does not change; a closed stdin still tells it.
- The app reads the engine's stdout as UTF-8. Python on Windows may write another encoding unless told otherwise.

## What is Mac-only and has to be written anew

| Part | On the Mac | Idea for Windows |
|---|---|---|
| Shortcuts | `NSEvent` monitors in `app/SpeechiApp.swift`; pairs of modifier keys, held or tapped | Low-level keyboard hook. Choose other defaults: Ctrl+Shift can switch the keyboard layout, Ctrl+Alt is AltGr. |
| Menu, Settings, overlay, command panel | AppKit | A tray icon, and windows that never take the focus. |
| Putting the text in | clipboard and Cmd+V, then the old clipboard comes back | Clipboard and Ctrl+V with `SendInput`. |
| Reading the screen | Accessibility, a picture from ScreenCaptureKit, text recognition with Vision (`app/CommandEyes.swift`) | UI Automation, Windows Graphics Capture, the OCR of Windows. |
| Clicking and typing | `CGEvent` (`app/CommandHands.swift`) | `SendInput`. A program without admin rights cannot control a window that has them. |
| The app's own Python | python-build-standalone in `build.sh` | The same project has builds for Windows. |
| Permissions, signing, package | macOS permissions, `codesign`, DMG | An installer. Without a certificate, SmartScreen warns. |

Keep these rules from the Mac version, whatever the technique:

- Paste only when the app from the start of the recording is still in front. Otherwise leave the text on the clipboard.
- Before each click, check that the target is still there and that no other window covers it.
- Stop as soon as the user presses a key or moves the mouse.
- The model gets no tools. The screen can hold text written by strangers.
- Never type into password fields.
- No speech, text or screen in a file or log unless the user has chosen that.

## An order to start in

**Idea**, each step gives something that can be used:

1. Get the engine's tests to pass on Windows.
2. Build whisper.cpp with the C code as a DLL. Start the engine by hand and send it a WAV file with the `file` command of the protocol.
3. A tray app with one shortcut: `start`, `stop`, paste the `result`. This is dictation.
4. Settings, the download window, an installer.
5. Translation.
6. Command mode: first the runner with its tests, then the eyes, last the hands. Leave out `CommandPlay`.
