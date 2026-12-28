# Third-party notices

Speechi's own code is under the MIT licence (`LICENSE`). It contains and downloads work of others, listed here.

One of them, TinyASR, is under the GPL-3.0-or-later. **An app with TinyASR inside, such as the one in the DMG, is therefore under the
GPL-3.0-or-later as a whole**, without any warranty; the text is `TinyASR-LICENSE.txt`. Its source: https://github.com/canrothi/speechi at the
tag of the version, with the TinyASR archive of the same release. `build.sh` names the exact version of whisper.cpp and Python and where they
come from, `engine/requirements-app.txt` those of the Python packages.

The app carries the licence texts: `Speechi.app/Contents/Resources/licenses` (in this repository `packaging/licenses`), and for the Python
packages the `*.dist-info/licenses` folders in `Contents/Resources/python/lib/python3.12/site-packages`.

## In the app

### Speech recognition

| What | Version | Licence | Text |
|---|---|---|---|
| [whisper.cpp](https://github.com/ggml-org/whisper.cpp) with ggml, built into `libspeechi_whisper.dylib` | 1.9.5 | MIT, (c) 2023-2026 The ggml authors | `whisper.cpp.txt` |
| [TinyASR](https://github.com/dkaraush/tinyasr), `libspeechi_tinyasr.dylib`, and its Turkish model `tr-az.tzf` | commit `39021c5` | GPL-3.0-or-later | `TinyASR-LICENSE.txt` |
| [Silero VAD](https://github.com/snakers4/silero-vad), the model `silero_vad.onnx`, taken from TinyASR | | MIT, (c) 2020-present Silero Team | `silero-vad.txt` |

TinyASR is unchanged. Its authors trained its models mainly on [YODAS v3](https://huggingface.co/datasets/espnet/yodas3) (CC BY 3.0).

ggml contains a function based on [YaRN](https://github.com/jquesnelle/yarn): MIT, (c) 2023 Jeffrey Quesnelle and Bowen Peng.

### Python

The app has a Python of its own: CPython 3.12.16 from [python-build-standalone](https://github.com/astral-sh/python-build-standalone),
release 20261215. These libraries are built into it. zlib, libedit and ncurses are not: Python uses the ones of macOS.

| What | Licence | Text |
|---|---|---|
| [CPython](https://www.python.org) | PSF-2.0 | `python/lib/python3.12/LICENSE.txt` in the app |
| [OpenSSL](https://www.openssl.org) 3.5.10 | Apache-2.0 | `openssl-3.txt` |
| [SQLite](https://sqlite.org) 3.55.0 | public domain | `sqlite.txt` |
| [bzip2](https://sourceware.org/bzip2/) | bzip2-1.0.6 | `bzip2.txt` |
| [liblzma (XZ Utils)](https://tukaani.org/xz/) | 0BSD | `liblzma.txt` |
| [libffi](https://github.com/libffi/libffi) | MIT | `libffi.txt` |
| [Expat](https://libexpat.github.io) 2.11.0 | MIT | `expat.txt` |
| [mpdecimal](https://www.bytereef.org/mpdecimal/) 4.0.0 | BSD-2-Clause | `mpdecimal.txt` |
| libuuid | BSD-3-Clause | `libuuid.txt` |

### Python packages

From [PyPI](https://pypi.org), the list is `engine/requirements-app.txt`.

| Package | Version | Licence |
|---|---|---|
| anyio | 4.15.1 | MIT |
| certifi | 2026.7.22 | MPL-2.0 |
| cffi | 2.1.1 | MIT-0 |
| click | 8.5.0 | BSD-3-Clause |
| filelock | 3.32.6 | MIT |
| fsspec | 2026.7.0 | BSD-3-Clause |
| h11 | 0.16.0 | MIT |
| httpcore | 1.0.9 | BSD-3-Clause |
| httpx | 0.28.1 | BSD-3-Clause |
| huggingface_hub | 1.30.0 | Apache-2.0 |
| idna | 3.19 | BSD-3-Clause |
| numpy | 2.5.3 | BSD-3-Clause AND 0BSD AND MIT AND Zlib AND CC0-1.0 |
| packaging | 26.3 | Apache-2.0 OR BSD-2-Clause |
| pycparser | 3.0 | BSD-3-Clause |
| PyYAML | 6.0.3 | MIT |
| sounddevice | 0.5.6 | MIT |
| tqdm | 4.70.0 | MPL-2.0 AND MIT |
| typing_extensions | 4.16.0 | PSF-2.0 |

certifi and tqdm are under the MPL-2.0. They are unchanged, and the app holds them as source files.

Two of these packages contain a library whose licence text they do not bring along:

| What | Inside | Licence | Text |
|---|---|---|---|
| [PortAudio](https://www.portaudio.com) 19.7.0 | sounddevice | MIT, (c) 1999-2006 Ross Bencina and Phil Burk | `portaudio.txt` |
| [LibYAML](https://github.com/yaml/libyaml) 0.2.5 | PyYAML | MIT, (c) 2017-2020 Ingy döt Net, (c) 2006-2016 Kirill Simonov | `libyaml.txt` |

## Downloaded later, not in the app

From Hugging Face:

| What | From | Licence |
|---|---|---|
| Whisper models in ggml format | [ggerganov/whisper.cpp](https://huggingface.co/ggerganov/whisper.cpp) | MIT there; OpenAI's own pages say MIT (large-v3-turbo) and Apache-2.0 (large-v3, small, tiny) |
| TinyASR models for languages other than Turkish | [TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR) | GPL-3.0 |

## Used, but neither contained nor downloaded

Command mode and translation start Claude Code, Codex or Google Antigravity, which you install yourself. They have their own terms.
