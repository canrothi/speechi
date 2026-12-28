# Speechi worker protocol

The app keeps one `engine/speechi_engine.py` process alive and exchanges one JSON object
per line. The engine records and transcribes; translation is made by the app (see Translation). The first input line is configuration. The worker then emits
`{"event":"status","status":"ready"}` without waiting for any model. Right after `ready` a background thread
preloads the selected Whisper model, because its first load can take seconds; `ready` never waits for it, and a dictation that arrives before the
load finishes simply waits on it inside the inference thread. A failed preload is logged to stderr and retried at the
first transcription. When the selected Whisper model is not in the Hugging Face cache yet, its download comes first and `ready` follows it
(see Downloads).

The app runs the engine with its own Python (`Contents/Resources/python`: python-build-standalone plus
`engine/requirements-app.txt`, prepared by `build.sh` in `~/.speechi/build`), as `python3.12 -I -B -u speechi_engine.py`: nothing of a
Python of the user gets in and nothing is written into the signed bundle. The tests run with a development venv: `python3.12 -m venv
~/.speechi/.venv-mlx`, then `~/.speechi/.venv-mlx/bin/python -m pip install -r engine/requirements-app.txt`.
`./build.sh --dmg` writes `dist/Speechi-<version>.dmg` and installs nothing.
`./build.sh --no-install` builds and signs the bundle without copying it into
`/Applications`. The build also compiles whisper.cpp v1.9.5 (Metal) plus `engine/speechi_whisper.c` into
`libspeechi_whisper.dylib` (cached in `~/.speechi/build`, copied next to `speechi_engine.py` in the bundle and signed
with the app identity); the engine loads it through `ctypes`. With `cargo` installed it also builds TinyASR into
`libspeechi_tinyasr.dylib` and puts it into the bundle with its model `tr-az.tzf` and `silero_vad.onnx`.

## Configuration and commands

The user-facing configuration keys are `asrModel` (default
`csukuangfj/sherpa-onnx-whisper-turbo`; alternatives
`openai/whisper-large-v3`, `csukuangfj/sherpa-onnx-whisper-small` and `csukuangfj/sherpa-onnx-whisper-tiny`; in a bundle with TinyASR also `TelegramMessenger/TinyASR`), `asrLanguage` (a two-letter
code, default `tr`, or `auto`) and `keepRecordings`. An unknown `asrModel` falls back to Whisper-turbo; an
unsupported `asrLanguage` falls back to `tr`. `translateLang` belongs to the app: a change needs no new engine. Every other key, also of an
older version, is ignored. The old
`Qwen/Qwen3-ASR-1.7B` model value migrates to the Whisper-turbo default.
`keepRecordings` (absent = keep): with `false`, the files of a job are deleted right after its `result` event. Each job remembers
in `keepRecording` whether it began that way; a job without the key, or one that began while recordings were kept, is never deleted. A
failed job stays for a retry.
Optional tuning keys: `vadRMSThreshold`
(threshold cap, default 0.012), `silenceSeconds` (default 1.2),
`preRollSeconds` (default 0.5), `tailSeconds` (default 0.4) and `commandSilenceSeconds` (pause that ends an utterance in
voice command mode, default 0.7, range 0.3-3).

Protocol lines are limited to 65,536 bytes.

Commands:

- `{"cmd":"start"}` begins capture.
- `{"cmd":"stop"}` ends capture and starts the processing deadline.
- `{"cmd":"cancel"}` cooperatively cancels the active job. A transcription
  already in progress cannot be interrupted, but its output is not committed.
- `{"cmd":"retry","jobId":"..."}` transcribes only what has no
  text yet. With no ID it chooses the newest recoverable job. `resume` is an
  alias.
- `{"cmd":"file","path":"/absolute/input.wav"}` sends a mono,
  16-bit, 16 kHz PCM WAV through the same segmentation/checkpoint/inference path
  without opening a microphone.
- `{"cmd":"command_start"}` and `{"cmd":"command_stop"}` turn voice command mode on and off (see below). Repeating
  either one only re-sends the current state.
- `{"cmd":"command_touch"}`, every 30 s while the app runs a task in voice command mode, restarts the idle timer like
  speech does. No event answers it; it does nothing while the mode is off.

- `{"cmd":"download_model"}` tries the download of the speech model again after `model` said `failed`.
- `{"cmd":"models"}` asks for the downloaded speech models; `{"cmd":"delete_model","file":"..."}` deletes one, named as in that list. Both are
  answered by `models` (see Downloads).

## Downloads

Speech model: `{"event":"model","state":"downloading"|"downloaded"|"failed","total":bytes,"error":"..."}` (`total` only with `downloading`, which comes
before anything slow, so that the app can show the download at once; `error` only with `failed`) and, twice a second and not in
`engine.log`, `{"event":"model_progress","done":bytes,"total":bytes}`. The file goes into the Hugging Face cache; a broken download
continues in `<sha256>.speechi-partial`, and the file gets its name only after its size and SHA-256 were right.

`{"event":"models","models":[{"file":"ggml-large-v3.bin","model":"openai/whisper-large-v3","languages":[],"size":bytes,"complete":true,"inUse":false}]}`:
`model` is a value of `asrModel`, `languages` those a TinyASR model is used for, `size` what deleting it gives back, `complete` is false for a
download that broke off. The cache belongs to other programs too, so only the files of `WHISPER_CHECKSUMS` and `TINYASR_PACKS` at their pinned revisions
are listed and deleted, and not when another revision or the shared store of the cache has the same file. The chosen model (`inUse`) is never deleted.

## Translation

The engine has no part in it. When the translate keys go down, the app sends `start` as for dictation and starts one new process of the
chosen command line program (`app/Translation.swift`, `app/CommandModels.swift`), so that it is ready when the speech ends. `result` goes to it as one
text in one turn, and the process ends after the answer. When it fails, the transcript goes to the clipboard and stays in the app's memory
for "Retry Last Job". `command.log` gets the provider, the model, the kind of a failure and the time, no text.

## Voice command mode

The engine listens through its own microphone stream until the mode goes off. No WAV and no job is written.

- `{"event":"command_state","state":"on"|"off","reason":"..."}`. Reasons: `user`, `idle` (120 s without
  speech, never in the middle of an utterance), `audio_stalled` (no audio block for 3 s), `mic_failed`,
  `decode_failed`, `parent_gone`. The microphone stream is closed before `off` is sent, and no command event follows `off`.
  Command mode never emits `error`, because the app treats every `error` as a failed dictation.
- `{"event":"command_partial","utteranceId":1,"text":"..."}`: live text of the open utterance, about every 0.5 s while
  new voice arrives. No partial follows its final.
- `{"event":"command_final","utteranceId":1,"text":"..."}`: the finished utterance. Empty text means it was discarded and
  must be cleared: text without a letter or digit, the Whisper artefact "altyazı m k", a segment that hit the 20 s hard
  cut (noise; it does not count as speech), or a dictation that started meanwhile.

While a job is active, command audio is dropped, waiting or open utterances are discarded and no command decode starts;
the idle timer restarts when the job ends. `command_partial` and `command_final` are never written to
`~/.speechi/engine.log`, and command text never goes to stderr.

## What is logged

With `keepRecordings: false` an event reaches `engine.log` only with the fields of `PLAIN_FIELDS`: no texts and no messages of errors.
Whatever the setting says, the app passes on only the stderr lines that begin with `speechi: ` to the system log; they name an error and its
place in the code, never its message.

## Events and recovery

Dictation: there is no live preview and no `partial` event: the text is pasted once, when it is final. `transcribed` segment events and checkpoints carry
`engine` (`whisper` or `tinyasr`; older jobs also have other names).

`status` events use `ready`, `recording`, `processing`, `retrying`, or
`cancelled`. `capture_live` (`{"event":"capture_live","jobId":"..."}`) is emitted once per dictation as soon as the microphone delivers non-zero audio (or after 450 ms of zeros for a muted input), so the UI shows the recording indicator only when audio is flowing. `segment` events identify `jobId`, `segmentId`, and stage
(`captured` or `transcribed`). `queue` reports bounded inference
work. `error` includes `code`, `stage`, and `recoverable`. On startup,
`recovery_available` identifies the newest interrupted/failed job. A `result`
event is emitted only after every required checkpoint succeeds; it contains the
final `result`, separate `sourceTranscript`, and `jobId`. `result` is the deterministic polish of the raw merged `sourceTranscript`
(collapsed spaces, no space before punctuation, capital at the start and after
`.!?…` with Turkish `i → İ` when `asrLanguage` is `tr`, and a final period after a
letter or digit).

A job made with `keepRecordings: false` says `"keepRecording": false` and is deleted after its `result`; one that failed, was cancelled or
broke off is deleted a day after it was made, or by an engine started with `--app-start` (the first one of each run of the app). No other job
is ever deleted.

Each `~/.speechi/jobs/<jobId>/` contains the complete raw WAV, speech-segment
WAVs, and an atomically replaced `job.json`. A job of an older version that says `"mode": "translate"` can still be retried and gives its transcript. Segment checkpoints include raw frame offsets; after a process crash
during capture, retry replays only the uncheckpointed raw tail (with the configured
overlap). A capture overflow is explicit and non-retryable because the raw
recording is incomplete. Pending inference work is kept on disk and fed lazily
through a bounded 32-item queue.

## Segmentation and model limits

Capture writes every audio block to the raw WAV. A dependency-free RMS detector
uses an adaptive threshold: 3 × the 10th percentile of the last 10 s of 20 ms
frame RMS, at least 0.002 and never above `vadRMSThreshold` (0.012), which is
also used until 0.5 s of history exists. It keeps 300 ms pre-roll, closes after
1.2 s silence, trims the closed segment's silent tail to 400 ms, requires 250 ms
voiced audio, and hard-caps a segment at 20 seconds. A hard cut
first looks for a quiet run of at least 150 ms in the preceding two seconds; this
keeps demonstrated sentence pauses near the limit from becoming mid-word cuts.
The selected boundary carries 350 ms into the next segment. Assembly removes a duplicate only at that
known overlap and only for an exact normalized match of at least two words;
ordinary repeated phrases are retained. This is an energy detector, not a
learned VAD, so quiet speech and noisy rooms still need real-user measurement.

With a Whisper model selected, the engine loads one whisper.cpp context (Metal GPU, flash attention) through the
shim, either on the preload thread after `ready` or lazily on first use. Decoding is greedy (`best_of` 1), no
timestamps, temperature fallback disabled, `language` from `asrLanguage` (`auto` = whisper.cpp language detection),
4 threads for every model. Model files are q8_0 ggml files from HF `ggerganov/whisper.cpp` at revision `5359861`
(`5359861c739e955e79d9a303bcbc70fb988958b1`): `ggml-large-v3-turbo-q8_0.bin` (turbo), `ggml-small-q8_0.bin` (small),
`ggml-tiny-q8_0.bin` (tiny). The `asrModel` config values keep their earlier `csukuangfj/sherpa-onnx-whisper-*`
names so existing `config.json` files keep working. Files come from the HF cache and are downloaded only when
missing (see Downloads). The native context is freed at engine exit (`atexit`); ggml aborts at process exit if a Metal context is
still alive. A Whisper output
without a letter or digit is an empty text.

With TinyASR selected, the engine decodes on the CPU (4 threads) through the library's live session, in pieces of 100 ms, in the language
`asrLanguage` (`auto` = `tr`: the library has to be told). The Turkish model is in the bundle; those of the other languages (`TINYASR_PACKS`, some hold several)
come from HF `TelegramMessenger/TinyASR` at a pinned revision, are kept compressed in the cache and unpacked in memory. The whole-file call of the library is faster but leaves out a passage in another language.

`sourceLanguage` is the configured
language code (empty for `auto`).
