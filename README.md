<img src="assets/app.svg" width="96" alt="">

# Speechi

Speechi is a small menu bar app for the Mac that turns speech into text, translates it, and carries out spoken requests.

## What it can do

| | Default shortcut | What happens |
|---|---|---|
| **Dictation** | hold Ctrl+Shift | Speak, then let go. The text is put where you type. |
| **Translation** | hold Opt+Shift | The same, but the text arrives in another language. |
| **Command mode** | tap Ctrl+Opt | Speechi listens until you tap again or have said nothing for 2 minutes. You say what the Mac should do, such as "open Notes and write a shopping list". |

You can change the shortcuts and the languages in Settings. There are 18 languages to choose from.

Command mode opens apps, clicks, types, scrolls and drags. It asks before it sends, deletes, buys or installs something, as far as it can
recognise that; "Never ask" in Settings turns the questions off. It does not type into password fields. A key, a mouse movement or the word
"stop" ends what it is doing.

Dictation needs nothing else. **Translation and command mode** need [Claude Code](https://claude.com/claude-code),
[Codex](https://github.com/openai/codex) or [Google Antigravity](https://antigravity.google) (its command line program `agy`), installed and signed in
with your own account, and the internet. Settings has a provider, a model and an effort for each of the two. Claude is the default.

**Before you choose Antigravity:** [Google's terms](https://antigravity.google/terms) may not allow this use, and Google may suspend your Antigravity
access. Google may also read what is sent, in command mode also your screen, unless you turn that off in Antigravity's settings.

## Install

You need a Mac with Apple Silicon (M1 or newer) and macOS 14 or later.

1. Download the DMG from the [latest release](../../releases/latest), open it and drag Speechi to Applications. Without admin rights, use a folder
   "Applications" in your home folder.
2. Open Speechi. macOS blocks the first start, because the app is not notarized by Apple. Close the message, open System Settings > Privacy &
   Security, scroll down to the note about Speechi and click "Open Anyway". macOS may ask for an administrator's password.
3. Two windows open. One shows the download of the speech model, the other the permissions:
   - **Microphone**: to hear you.
   - **Accessibility**: to notice the shortcuts and to put the text where you type.
   - **Screen Recording**: only for command mode, to see the screen.

Speechi downloads the speech model (Whisper turbo), about 0.9 GB, at the first start. Settings offers three others, from 45 MB to 3.1 GB,
and TinyASR: small and quick, with a model of about 35 MB for each language. The Turkish one is already inside the app, another one is
downloaded when you choose its language.

The window "Downloads", in the menu of Speechi's icon, lists the downloaded speech models with their sizes. You can delete there
the ones you do not use; a deleted one is downloaded again when you choose it.

## Privacy

- Dictation runs on your Mac: sound and text stay there. Speechi sends no usage data to anyone.
- For a translation, the sound stays on your Mac too. The text goes to Claude, Codex or Google (Antigravity), whichever you chose, under your own account
  and their rules. Speechi asks once before the first text goes to a provider. When a translation fails, the original text is put on the clipboard.
- "Keep dictation recordings and texts" in Settings is off on a new installation. A recording is then deleted as soon as its text is there. One
  that failed stays for a Retry until Speechi starts again, at most about a day while it runs. The logs in `~/.speechi` hold times and states, no texts.
- With that setting on, recordings and texts stay in `~/.speechi` on your Mac. Translations are never kept.
- In command mode, your spoken request and what is on your screen go to the provider you chose for it, in the same way.
- Speechi asks Claude and Codex to save nothing on your Mac. Antigravity always saves the conversation, in command mode with the screens: in a folder
  that only you can read and that Speechi deletes when the translation is made or command mode ends, or at its next start after a crash.
- The speech model is downloaded from Hugging Face, without a login.

## Known limits

- Apple Silicon only, macOS 14 or later. It has not been tried on macOS 14 and 15 yet.
- The default speech language is Turkish. Change it in Settings; "Auto" is unreliable.
- Command mode acts on your real screen, with the real mouse and keyboard. It can misunderstand you and make mistakes. Watch it.
- Antigravity was slower than Claude and Codex in a first measurement, and an update of `agy` can stop it from working with Speechi.
- The questions before a risky click know Turkish and English words. In other languages they depend on the model.
- Whisper can invent words when a recording is very short.
- With TinyASR you have to choose the language you speak; it has no "Auto". We have used it only in Turkish; its authors have
  [measured the others](https://dkaraush.github.io/tinyasr/benchmark.html). It is a young project and can
  [drop the first word of a sentence](https://github.com/dkaraush/tinyasr/issues/30).

## Build from source

You need an Apple Silicon Mac, Apple's command line tools (`xcode-select --install`), `cmake` (for example `brew install cmake`) and an internet
connection. With [Rust](https://rustup.rs) (`cargo`) TinyASR is built in; without it the app has only Whisper.
It was last built with Swift 6.4 on macOS 27.

```sh
./build.sh               # build and install to /Applications (or ~/Applications)
./build.sh --no-install  # build Speechi.app in this folder
./build.sh --dmg         # build dist/Speechi-<version>.dmg
```

The first build downloads whisper.cpp, TinyASR, a Python and its packages into `~/.speechi/build`; later builds use them again.
Without a certificate the app is signed ad hoc. It works, but macOS asks for the permissions again after every new build. To avoid that, make a
code signing certificate in Keychain Access and build with `SPEECHI_SIGN_IDENTITY="<its name>" ./build.sh`.

Tests, after a build:

```sh
~/.speechi/build/python/bin/python3.12 -B -m unittest discover -s tests   # the engine; needs no model and no microphone
```

The Swift tests are programs of their own. The command for each stands at the top of `tests/command_*_test.swift`.

## How it is built

A native app (Swift, AppKit) keeps one Python process running, the engine. They exchange lines of JSON, described in
[docs/protocol.md](docs/protocol.md).

- The **engine** records, finds the pauses, and transcribes with [whisper.cpp](https://github.com/ggml-org/whisper.cpp) on the GPU or
  [TinyASR](https://github.com/dkaraush/tinyasr) on the CPU.
- The **app** has everything you see: shortcuts, menu, windows, pasting.
- **Translation** is in the app (`Translation`): each one starts the chosen program anew, without tools, and ends it after the answer.
- **Command mode** is in the app. Its eyes read the front window (`CommandEyes`), a model writes a plan, one step per line (`CommandModels`), the runner checks
  each step (`CommandRunner`), and the hands carry it out (`CommandHands`). `CommandPlay` is an experiment: it plays games.

| Folder | What is in it |
|---|---|
| `app/` | the Mac app, in Swift |
| `engine/` | the engine, its list of packages, and the C code that connects it to whisper.cpp |
| `assets/` | icons, their SVG sources, and the script that draws them |
| `packaging/` | the note in the DMG, licence texts |
| `tests/` | tests for the engine and for command mode |
| `docs/` | the protocol, notes for a Windows version |

## A Windows version

There is none, but parts of Speechi can be used again: the engine and its protocol, the prompts and rules of command mode. The Mac app has to be
written anew. [docs/windows.md](docs/windows.md) says what is what and where to start.

## Licence

The code in this repository is under the [MIT licence](LICENSE).

The app in the DMG also contains TinyASR, which is under the GPL-3.0-or-later. That is why **the app as a whole is under the
[GPL-3.0-or-later](https://www.gnu.org/licenses/gpl-3.0.html)**: you may use it for anything, and whoever passes it on, changed or not, has to
offer its source under the same licence. The source of a release is this repository at its tag, and the TinyASR archive next to the DMG. An app
built without `cargo` has no TinyASR in it and nothing under the GPL.

What Speechi contains and downloads has its own licences: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
