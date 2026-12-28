#!/usr/bin/env python3
"""The engine of Speechi: recording and Whisper in one lasting process (newline-delimited JSON on stdin/stdout)."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True  # the app's own Python lives in the signed bundle


def note(text: str) -> None:
    """For the system log of the Mac: the app passes on only lines that begin like this. Never a text, and no message of an error, which may hold one."""
    print(f"speechi: {text}", file=sys.stderr, flush=True)


def error_name(error: BaseException) -> str:
    """What failed and where, without its message."""
    trace, places = error.__traceback__, []
    while trace is not None:
        places.append(f"{trace.tb_frame.f_code.co_filename.rpartition('/')[2]}:{trace.tb_lineno}"); trace = trace.tb_next
    return type(error).__name__ + (" at " + " > ".join(places[-4:]) if places else "")


if __name__ == "__main__": sys.excepthook = lambda kind, error, trace: note(f"stopped by {error_name(error)}")

import atexit
import contextlib
import errno
import gzip
import hashlib
import json
import os
import queue
import re
import shutil
import threading
import time
import uuid
import wave
from collections import deque
from pathlib import Path
from typing import Any, Optional

import numpy as np

os.environ["HF_HUB_DISABLE_PROGRESS_BARS"] = os.environ["HF_HUB_DISABLE_XET"] = "1"  # we report progress and continue downloads ourselves
os.environ["HF_HUB_DISABLE_TELEMETRY"] = os.environ["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"  # the models are public: nothing about the user goes with the request

SAMPLE_RATE = 16_000
MAX_INPUT_LINE_BYTES = 65_536
WHISPER_LARGE_V3 = "openai/whisper-large-v3"
WHISPER_TURBO = "csukuangfj/sherpa-onnx-whisper-turbo"
WHISPER_SMALL = "csukuangfj/sherpa-onnx-whisper-small"
WHISPER_TINY = "csukuangfj/sherpa-onnx-whisper-tiny"
# Config value (kept from the sherpa era so config.json keeps working) -> (ggml file, pinned revision of
# ggerganov/whisper.cpp, CPU threads).
WHISPER_GGML_REPO = "ggerganov/whisper.cpp"
WHISPER_MODELS = {
    WHISPER_LARGE_V3: ("ggml-large-v3.bin", "5359861c739e955e79d9a303bcbc70fb988958b1", 4),
    WHISPER_TURBO: ("ggml-large-v3-turbo-q8_0.bin", "5359861c739e955e79d9a303bcbc70fb988958b1", 4),
    WHISPER_SMALL: ("ggml-small-q8_0.bin", "5359861c739e955e79d9a303bcbc70fb988958b1", 4),
    WHISPER_TINY: ("ggml-tiny-q8_0.bin", "5359861c739e955e79d9a303bcbc70fb988958b1", 4),
}
# Size and SHA-256 of these files at the pinned revision.
WHISPER_CHECKSUMS = {
    "ggml-large-v3.bin": (3095033483, "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2"),
    "ggml-large-v3-turbo-q8_0.bin": (874188075, "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1"),
    "ggml-small-q8_0.bin": (264464607, "49c8fb02b65e6049d5fa6c04f81f53b867b5ec9540406812c643f177317f779f"),
    "ggml-tiny-q8_0.bin": (43537433, "c2085835d3f50733e2ff6e4b41ae8a2b8d8110461e18821b09a15c40c42d1cca"),
}
NATIVE_LIB = Path(__file__).resolve().parent / "libspeechi_whisper.dylib"
# TinyASR (GPL-3.0-or-later). build.sh puts the library, its Turkish model and its pause detector next to this file; without them
# TinyASR does not exist for the engine or in Settings.
TINYASR = "TelegramMessenger/TinyASR"
TINYASR_LIB = NATIVE_LIB.with_name("libspeechi_tinyasr.dylib")
TINYASR_THREADS = 4
TINYASR_REVISION = "7a22af6ecb5b28aab96afb92be6b528b079a4d7d"
# Its models for the other languages of Settings, downloaded when one is chosen: file -> (languages, size, SHA-256) at that revision.
# English is in several; the authors measure it with the one of Russian.
TINYASR_PACKS = {
    "ar": ("ar", 31288180, "ab77dcb6a17fd2b4b0d0ecf1534f6b1147ab28dbabcd6e5a4c4340bdd5eeb4e3"),
    "el": ("el", 35845004, "d3f8672c1908d2bcc34c92ee33b32ea89deea0c0e94559b923d5b4a7f3cc2361"),
    "en-es-it-pt": ("es it pt", 32201841, "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20"),
    "en-ru-uk": ("en ru", 33400935, "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53"),
    "fr-de": ("fr de", 32274593, "bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226"),
    "hi-mr-ur": ("hi", 31845582, "e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed"),
    "ja": ("ja", 38764152, "a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7"),
    "ko": ("ko", 37771646, "90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0"),
    "nl-sv-no-da-is-af": ("nl sv", 38278216, "f3953e13b986071c11fc333ae6d9ca973fc0a67e9364fb5203e4ac7082e8d234"),
    "pl-cs-sk": ("pl cs", 31813763, "66ecf9a7b787e9dc77e8b1eb56357e38f309101ea8c531825b34961f8da891fd"),
    "zh": ("zh", 37248428, "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59"),
}
TINYASR_PACK = {language: name for name, (languages, *_) in TINYASR_PACKS.items() for language in languages.split()}
IDLE_POLL_SECONDS = 30
COMMAND_IDLE_SECONDS = 120  # command mode turns itself off after this long without speech
COMMAND_STALL_SECONDS = 3
COMMAND_PARTIAL_SECONDS = .5
UNLOGGED_EVENTS = {"command_partial", "command_final", "model_progress"}  # command text never reaches engine.log
# All that engine.log gets when recordings are not kept: a new field of an event is left out until it stands here.
PLAIN_FIELDS = {"event", "status", "stage", "state", "reason", "kind", "code", "source", "engine", "sourceLanguage", "jobId", "segmentId",
                "hardCut", "recoverable", "pending", "pendingSegments", "seconds", "updatedAt"}
UNKEPT_SECONDS = 86_400  # so long a job that failed waits for its Retry when recordings are not kept
ASR_MODEL = WHISPER_TURBO
DEFAULT_ASR_LANGUAGE = "tr"
WHISPER_LANGUAGES = {"en", "tr", "de", "fr", "es", "it", "pt", "nl", "ru", "ar",
                     "zh", "ja", "ko", "hi", "pl", "sv", "cs", "el"}
LANGUAGE_CODES = {
    "Chinese": "zh", "English": "en", "Cantonese": "yue", "Arabic": "ar",
    "German": "de", "French": "fr", "Spanish": "es", "Portuguese": "pt",
    "Indonesian": "id", "Italian": "it", "Korean": "ko", "Russian": "ru",
    "Thai": "th", "Vietnamese": "vi", "Japanese": "ja", "Turkish": "tr",
    "Hindi": "hi", "Malay": "ms", "Dutch": "nl", "Swedish": "sv",
    "Danish": "da", "Finnish": "fi", "Polish": "pl", "Czech": "cs",
    "Filipino": "fil", "Persian": "fa", "Greek": "el", "Romanian": "ro",
    "Hungarian": "hu", "Macedonian": "mk",
}
LANGUAGE_CODE_BY_CASEFOLD = {name.casefold(): code for name, code in LANGUAGE_CODES.items()}
LANGUAGE_CODE_BY_CASEFOLD.update({code: code for code in LANGUAGE_CODES.values()})


def normalized_config(raw: dict[str, Any]) -> dict[str, Any]:
    """What the engine uses of config.json; other keys, of the app or of older versions, are ignored."""
    configured_model = str(raw.get("asrModel", ASR_MODEL))[:200]
    if configured_model not in WHISPER_MODELS and not (configured_model == TINYASR and TINYASR_LIB.exists()):
        configured_model = ASR_MODEL
    language = str(raw.get("asrLanguage", DEFAULT_ASR_LANGUAGE))[:40].casefold()
    if language != "auto":
        language = LANGUAGE_CODE_BY_CASEFOLD.get(language, "")
        if language not in WHISPER_LANGUAGES: language = DEFAULT_ASR_LANGUAGE
    elif configured_model == TINYASR: language = DEFAULT_ASR_LANGUAGE  # it has to be told the language

    def integer(key, default, low, high):
        try: return min(high, max(low, int(raw.get(key, default))))
        except (TypeError, ValueError): return default

    def number(key, default, low, high):
        try: return min(high, max(low, float(raw.get(key, default))))
        except (TypeError, ValueError): return default

    return {
        "asr_model": configured_model,
        "asr_language": language,
        "jobs_root": Path(os.path.expanduser(str(raw.get("jobsPath", "~/.speechi/jobs")))),
        "max_segment_seconds": number("maxSegmentSeconds", 20, 5, 30),
        "overlap_seconds": number("hardCutOverlapSeconds", .35, 0, 1),
        "silence_seconds": number("silenceSeconds", 1.2, .2, 3),
        "command_silence_seconds": number("commandSilenceSeconds", .7, .3, 3),
        "pre_roll_seconds": number("preRollSeconds", .5, 0, 1),
        "tail_seconds": number("tailSeconds", .4, 0, 3),
        "min_speech_seconds": number("minSpeechSeconds", .25, .05, 2),
        "rms_threshold": number("vadRMSThreshold", .012, .0001, .5),
        "deadline_seconds": integer("jobDeadlineSeconds", 900, 30, 3600),
        "max_result_chars": integer("maxResultChars", 100_000, 1000, 500_000),
        "capture_queue_blocks": integer("captureQueueBlocks", 320, 32, 2048),
        "keep_recordings": raw.get("keepRecordings") is not False,  # an older config has no such key: keep
    }


class EventSink:
    def __init__(self, stream=None, log_path: Optional[Path] = None, logs_texts: bool = True):
        self.stream, self.log_path, self.logs_texts = stream or sys.stdout, log_path, logs_texts
        self.lock = threading.Lock()

    def send(self, event: dict[str, Any]) -> None:
        encoded = json.dumps(event, ensure_ascii=False, separators=(",", ":"))
        with self.lock:
            if self.log_path and event.get("event") not in UNLOGGED_EVENTS:
                line = encoded if self.logs_texts else json.dumps({key: value for key, value in event.items() if key in PLAIN_FIELDS}, separators=(",", ":"))
                self.log_path.parent.mkdir(parents=True, exist_ok=True)
                with self.log_path.open("a", encoding="utf-8") as handle:
                    handle.write(line[:4000] + "\n")
            print(encoded, file=self.stream, flush=True)


class Segmenter:
    """Bounded-memory energy/silence segmenter for mono float PCM.

    The voice threshold follows the room's noise floor (10th percentile of the
    last 10 s of 20 ms frame RMS, times 3) but never exceeds `rms_threshold`,
    so quiet speech in a quiet room is kept and noisy rooms behave as before.
    Frames of a starting microphone (dead zero) and voiced frames of an open
    segment are not part of the noise floor.
    """
    FRAME = int(.02 * SAMPLE_RATE)

    def __init__(self, cfg: dict[str, Any], base_frame: int = 0):
        self.base_threshold = self.threshold = cfg["rms_threshold"]
        self.history: deque[float] = deque(maxlen=500)
        self.silence = int(cfg["silence_seconds"] * SAMPLE_RATE)
        # Command mode only: after `soft_after` of speech a shorter pause already ends the segment; 0 = off.
        self.soft_silence = round(cfg.get("soft_silence_seconds", 0.0) * SAMPLE_RATE)
        self.soft_after = round(cfg.get("soft_after_seconds", 0.0) * SAMPLE_RATE)
        self.last_cut_kind = ""  # of the last segment: "silence", "short", "soft20" or "hard20"
        self.tail = int(cfg["tail_seconds"] * SAMPLE_RATE)
        self.minimum = int(cfg["min_speech_seconds"] * SAMPLE_RATE)
        self.pre_limit = int(cfg["pre_roll_seconds"] * SAMPLE_RATE)
        self.maximum = int(cfg["max_segment_seconds"] * SAMPLE_RATE)
        self.overlap = int(cfg["overlap_seconds"] * SAMPLE_RATE)
        self.pre: deque[np.ndarray] = deque(); self.pre_size = 0
        self.parts: list[np.ndarray] = []
        self.size = self.voiced = self.trailing = 0
        self.active = self.from_overlap = False
        self.position = base_frame; self.active_start = base_frame

    def _frame_rms(self, block: np.ndarray) -> np.ndarray:
        """RMS of each full 20 ms frame; a shorter rest is left out."""
        frames = block[:len(block) // self.FRAME * self.FRAME].reshape(-1, self.FRAME)
        return np.sqrt(np.mean(np.square(frames), axis=1, dtype=np.float64))

    def _adapt(self, block: np.ndarray) -> None:
        rms = self._frame_rms(block)
        heard = rms > 1e-6
        if self.active: heard &= rms < self.threshold
        self.history.extend(rms[heard].tolist())
        if len(self.history) >= 5:
            floor = float(np.percentile(self.history, 10))
            self.threshold = min(self.base_threshold, max(.002, 3 * floor))

    def _is_voice(self, block: np.ndarray) -> bool:
        """True when any 20 ms of the block is voiced: a soft onset must not be averaged away."""
        rest = block[len(block) // self.FRAME * self.FRAME:]
        if len(rest) and float(np.sqrt(np.mean(np.square(rest), dtype=np.float64))) >= self.threshold: return True
        return bool(np.any(self._frame_rms(block) >= self.threshold))

    def _remember(self, block: np.ndarray) -> None:
        if not self.pre_limit: return
        self.pre.append(block.copy()); self.pre_size += len(block)
        while self.pre and self.pre_size - len(self.pre[0]) >= self.pre_limit:
            self.pre_size -= len(self.pre.popleft())

    def _soft_cut(self, audio: np.ndarray) -> int:
        """Prefer a >=150 ms quiet run in the final 2 s over a mid-word hard cut."""
        frame = int(.02 * SAMPLE_RATE); begin = max(0, self.maximum - 2 * SAMPLE_RATE)
        quiet = []
        for offset in range(begin, min(len(audio), self.maximum), frame):
            part = audio[offset:min(offset + frame, self.maximum)]
            quiet.append((offset, float(np.sqrt(np.mean(np.square(part), dtype=np.float64))) < self.threshold))
        runs, run_start = [], None
        for offset, is_quiet in quiet + [(self.maximum, False)]:
            if is_quiet and run_start is None: run_start = offset
            elif not is_quiet and run_start is not None:
                if offset - run_start >= int(.15 * SAMPLE_RATE): runs.append((run_start, offset))
                run_start = None
        if not runs: return self.maximum
        start, end = max(runs, key=lambda run: (run[1] - run[0], run[1]))
        return (start + end) // 2

    def feed(self, input_block: np.ndarray) -> list[tuple[np.ndarray, bool, bool, int, int]]:
        block = np.clip(np.asarray(input_block, dtype=np.float32).reshape(-1), -1, 1)
        if not len(block): return []
        block_start = self.position; self.position += len(block)
        self._adapt(block)
        is_voice = self._is_voice(block)
        if not self.active:
            if not is_voice:
                self._remember(block); return []
            self.parts = list(self.pre) + [block]; self.size = sum(map(len, self.parts))
            self.active_start = block_start - self.pre_size
            self.pre.clear(); self.pre_size = 0
            self.active = True; self.voiced = len(block); self.trailing = 0
        else:
            self.parts.append(block); self.size += len(block)
            if is_voice: self.voiced += len(block); self.trailing = 0
            else: self.trailing += len(block)
        if self.size >= self.maximum:
            audio = np.concatenate(self.parts)
            cut = self._soft_cut(audio)
            end = self.active_start + cut
            item = (audio[:cut], cut == self.maximum, self.from_overlap, self.active_start, end)
            self.last_cut_kind = "hard20" if cut == self.maximum else "soft20"
            if cut == self.maximum:
                self.history.extend(self._frame_rms(audio[:cut]).tolist())
                self.threshold = min(self.base_threshold, max(.002, 3 * float(np.percentile(self.history, 10))))
            carry = audio[max(0, cut - self.overlap):]
            self.parts = [carry.copy()] if len(carry) else []
            self.size = len(carry); self.voiced = self.trailing = 0
            for offset in range(cut, len(audio), int(.02 * SAMPLE_RATE)):
                part = audio[offset:offset + int(.02 * SAMPLE_RATE)]
                if float(np.sqrt(np.mean(np.square(part), dtype=np.float64))) >= self.threshold:
                    self.voiced += len(part); self.trailing = 0
                else: self.trailing += len(part)
            self.active = self.from_overlap = bool(len(carry)); self.active_start = end - min(self.overlap, cut)
            return [item]
        is_short = self.soft_after > 0 and self.soft_silence > 0 and self.size >= self.soft_after and self.trailing >= self.soft_silence
        if self.trailing >= self.silence or is_short:
            kind = "silence" if self.trailing >= self.silence else "short"
            item = self._finish(kind); return [item] if item else []
        return []

    def _finish(self, kind: str = "silence") -> Optional[tuple[np.ndarray, bool, bool, int, int]]:
        audio = np.concatenate(self.parts) if self.parts else np.empty(0, np.float32)
        keep, overlap = self.voiced >= self.minimum, self.from_overlap
        # The end of the pause is the pre-roll of the next utterance: a soft onset can lie just before the cut.
        carry = min(len(audio), self.trailing, self.pre_limit)
        self.pre.clear(); self.pre_size = 0
        for offset in range(len(audio) - carry, len(audio), self.FRAME): self._remember(audio[offset:offset + self.FRAME])
        drop = min(len(audio), max(0, self.trailing - self.tail))  # keep only a short silent tail
        audio = audio[:len(audio) - drop]; end = self.position - drop
        self.parts = []; self.size = self.voiced = self.trailing = 0
        self.active = self.from_overlap = False
        if not keep or not len(audio): return None
        self.last_cut_kind = kind
        return (audio, False, overlap, self.active_start, end)

    def finish(self) -> list[tuple[np.ndarray, bool, bool, int, int]]:
        item = self._finish() if self.active else None
        return [item] if item else []


def write_wav(path: Path, audio: np.ndarray) -> None:
    pcm = (np.clip(audio, -1, 1) * 32767).astype("<i2")
    with wave.open(str(path), "wb") as handle:
        handle.setnchannels(1); handle.setsampwidth(2); handle.setframerate(SAMPLE_RATE)
        handle.writeframes(pcm.tobytes())


def merge_with_known_overlap(before: str, after: str, known_overlap: bool) -> str:
    """Deduplicate 2+ words only at an explicitly known forced overlap."""
    before, after = before.strip(), after.strip()
    if not before or not after: return before or after
    if not known_overlap: return before + " " + after
    left, right = before.split(), after.split()
    for size in range(min(24, len(left), len(right)), 1, -1):
        clean = lambda words: [re.sub(r"\W+", "", word).casefold() for word in words]
        if clean(left[-size:]) == clean(right[:size]) and all(clean(right[:size])):
            return " ".join(left + right[size:])
    return before + " " + after


def read_wav(path: str) -> np.ndarray:
    with wave.open(str(path), "rb") as source:
        if (source.getnchannels(), source.getsampwidth(), source.getframerate()) != (1, 2, SAMPLE_RATE):
            raise ValueError("WAV must be mono 16-bit PCM at 16000 Hz")
        return np.frombuffer(source.readframes(source.getnframes()), dtype="<i2").astype(np.float32) / 32768


def polish_text(text: str, language: str = "") -> str:
    """Deterministic final cleanup: spacing, sentence-initial capitals, terminal period."""
    text = re.sub(r"\s+", " ", text).strip()
    text = re.sub(r"\s+([,.;:!?…])", r"\1", text)
    if not text: return text
    upper = (lambda char: "İ" if char == "i" else char.upper()) if language == "tr" else str.upper
    text = re.sub(r"(^|[.!?…]\s+)(\w)", lambda match: match.group(1) + upper(match.group(2)), text)
    return text + "." if re.search(r"\w$", text) else text


class JobStore:
    def __init__(self, root: Path):
        self.root = root; self.root.mkdir(parents=True, exist_ok=True)
        self.jobs: dict[str, dict[str, Any]] = {}; self.lock = threading.RLock()
        self.unkept: dict[str, float] = {}  # jobs with `keepRecording: false` that still have files -> when they were made

    def create(self, keep: bool = True) -> dict[str, Any]:
        job_id, now = uuid.uuid4().hex, time.time()
        directory = self.root / job_id; directory.mkdir(mode=0o700)
        job = {"version": 1, "jobId": job_id, "status": "recording", "createdAt": now, "attemptStartedAt": now, "updatedAt": now,
               "captureComplete": False, "cancelled": False, "segments": [], "errors": [], "keepRecording": keep,
               "rawAudioPath": str(directory / "raw.wav")}
        with self.lock:
            self.jobs[job_id] = job; self.save(job)
            if keep is False: self.unkept[job_id] = now
        return job

    def save(self, job: dict[str, Any]) -> None:
        with self.lock:
            job["updatedAt"] = time.time()
            path = self.root / job["jobId"] / "job.json"; temporary = path.with_suffix(".json.tmp")
            with temporary.open("w", encoding="utf-8") as handle:
                json.dump(job, handle, ensure_ascii=False, indent=2, sort_keys=True)
                handle.flush(); os.fsync(handle.fileno())
            os.replace(temporary, path)

    def discard(self, job: dict[str, Any]) -> None:
        """Delete the files of a job that is delivered or too old. Only a job that began while recordings were not kept says
        `keepRecording: false`; a job without that key is older than the setting and stays. Our own file names only, and never through a link."""
        job_id = str(job.get("jobId"))
        if job.get("keepRecording") is not False or not re.fullmatch(r"[0-9a-f]{32}", job_id): return
        directory = self.root / job_id
        with self.lock:
            self.jobs.pop(job_id, None); self.unkept.pop(job_id, None)
            if directory.is_symlink(): return
            try:
                for path in sorted(directory.iterdir(), reverse=True):  # job.json last
                    if re.fullmatch(r"raw\.wav|segment-\d{4,}\.wav|job\.json(\.tmp)?", path.name): path.unlink()
                directory.rmdir()
            except OSError as error: note(f"recording not deleted: {error_name(error)}")

    def delete_unkept(self, made_before: float, active: Optional[str]) -> None:
        with self.lock:
            for job_id, made in list(self.unkept.items()):
                if made < made_before and job_id != active: self.discard({"jobId": job_id, "keepRecording": False})

    def load(self, job_id: str) -> Optional[dict[str, Any]]:
        if not re.fullmatch(r"[0-9a-f]{32}", job_id): return None
        with self.lock:
            if job_id in self.jobs: return self.jobs[job_id]
            try: job = json.loads((self.root / job_id / "job.json").read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError): return None
            self.jobs[job_id] = job; return job

    def recoverable(self) -> list[dict[str, Any]]:
        found = []
        for path in self.root.glob("*/job.json"):
            try: job = json.loads(path.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError): continue
            if job.get("keepRecording") is False and job.get("jobId") == path.parent.name:
                made = job.get("createdAt"); self.unkept[path.parent.name] = made if isinstance(made, (int, float)) else 0
            if job.get("status") in {"recording", "processing", "failed", "interrupted"}:
                if job["status"] in {"recording", "processing"}:
                    job["status"] = "interrupted"
                    self.jobs[job["jobId"]] = job; self.save(job)
                found.append(job)
        return sorted(found, key=lambda item: item.get("updatedAt", 0), reverse=True)


# ── Downloads ──
# Models live in the Hugging Face cache, in its own layout, so other programs and older versions of Speechi share them.

def cached_file(repo: str, revision: str, name: str) -> Path:
    """Where the cache keeps this file, whether it is there or not."""
    from huggingface_hub import constants
    return Path(constants.HF_HUB_CACHE) / f"models--{repo.replace('/', '--')}" / "snapshots" / revision / name


def has_file(path: Path, size: int) -> bool:
    try: return path.stat().st_size == size
    except OSError: return False


def file_size(path: Path) -> int:
    try: return path.stat().st_size
    except OSError: return 0


@contextlib.contextmanager
def ticking(report):
    """Calls `report` twice a second while a download runs, and once more at its end."""
    ended = threading.Event()
    def run():
        report()
        while not ended.wait(.5): report()
    thread = threading.Thread(target=run, name="speechi-progress", daemon=True); thread.start()
    try: yield
    finally: ended.set(); thread.join(); report()


def need_space(folder: Path, size: int) -> None:
    if shutil.disk_usage(folder).free < size + 500_000_000:
        raise OSError(errno.ENOSPC, "Not enough disk space")


def fetch_file(repo: str, revision: str, name: str, size: int, sha256: str, report) -> None:
    """One large file into the cache; `report(bytes)` while it runs. A broken download continues where it stopped, and the file
    gets its name only after its checksum was right."""
    from huggingface_hub import hf_hub_url
    from huggingface_hub.file_download import http_get
    target = cached_file(repo, revision, name)
    if has_file(target, size): return
    blob = cached_file(repo, revision, "").parents[1] / "blobs" / sha256; partial = blob.with_name(f"{sha256}.speechi-partial")
    blob.parent.mkdir(parents=True, exist_ok=True); target.parent.mkdir(parents=True, exist_ok=True)
    if not has_file(blob, size):
        if file_size(partial) > size: partial.unlink()
        need_space(blob.parent, size - file_size(partial))
        with partial.open("ab") as handle, ticking(lambda: report(file_size(partial))):
            http_get(hf_hub_url(repo, name, revision=revision), handle, resume_size=handle.tell(), expected_size=size,
                     headers={"Accept-Encoding": "identity"})
        with partial.open("rb") as handle: is_right = hashlib.file_digest(handle, "sha256").hexdigest() == sha256
        if not is_right: partial.unlink(); raise RuntimeError("The downloaded file was damaged. Please try again.")
        os.replace(partial, blob)
    link = target.with_name(f"{target.name}.speechi-link"); link.unlink(missing_ok=True)
    link.symlink_to(os.path.relpath(blob, target.parent)); os.replace(link, target)


def download_problem(error: BaseException) -> str:
    """What the user reads when a download failed."""
    import httpx
    from huggingface_hub.errors import LocalEntryNotFoundError
    cause: Optional[BaseException] = error
    while cause is not None:
        if isinstance(cause, (httpx.TransportError, LocalEntryNotFoundError)):
            return "The download server cannot be reached. Check the internet connection and try again."
        if isinstance(cause, OSError) and cause.errno == errno.ENOSPC: return "There is not enough free disk space for this download."
        cause = cause.__cause__ or cause.__context__
    return (str(error).strip().splitlines() or [type(error).__name__])[0][:300]


def whisper_files(repo: str) -> tuple[str]:
    return (WHISPER_MODELS[repo][0],)


def model_download(cfg: dict[str, Any]) -> Optional[tuple[str, str, str, int, str]]:
    """The file of the chosen speech model, as `fetch_file` takes it; None: it is inside the app."""
    if cfg["asr_model"] == TINYASR:
        pack = TINYASR_PACK.get(cfg["asr_language"])
        return (TINYASR, TINYASR_REVISION, f"models/{pack}.tzf.gz", *TINYASR_PACKS[pack][1:]) if pack else None
    name = whisper_files(cfg["asr_model"])[0]
    return (WHISPER_GGML_REPO, WHISPER_MODELS[cfg["asr_model"]][1], name, *WHISPER_CHECKSUMS[name])


def downloaded_model(cfg: dict[str, Any]) -> Path:
    repo, revision, name, size, _ = model_download(cfg); path = cached_file(repo, revision, name)
    if not has_file(path, size): raise RuntimeError("The speech model is not downloaded yet")
    return path


def has_speech_model(cfg: dict[str, Any]) -> bool:
    download = model_download(cfg)
    return download is None or has_file(cached_file(*download[:3]), download[3])


def model_downloads() -> list[tuple[str, list[str], tuple[str, str, str, int, str]]]:
    """Every speech model Speechi downloads: the value of `asrModel`, the languages of a TinyASR model, and what `model_download` says."""
    models = [(model, []) for model in WHISPER_MODELS] + [(TINYASR, languages.split()) for languages, *_ in TINYASR_PACKS.values()]
    return [(model, languages, model_download({"asr_model": model, "asr_language": (languages or [""])[0]})) for model, languages in models]


def deletable_files(repo: str, revision: str, name: str, _size: int, sha256: str) -> list[Path]:
    """What of a model may go from the cache, which other programs use too: the link at our revision, its file, a download that broke off."""
    link = cached_file(repo, revision, name); folder = cached_file(repo, revision, "").parents[1]
    blob = folder / "blobs" / sha256; partial = blob.with_name(f"{sha256}.speechi-partial")
    # Somebody else's too: the file lies in the store that all repositories share, or another revision links to it.
    is_shared = blob.is_symlink() or any(path != link and path.is_symlink() and path.resolve() == blob.resolve()
                                         for path in (folder / "snapshots").rglob("*"))
    return [path for path in ([partial] if is_shared else [link, blob, partial]) if path.is_symlink() or path.is_file()]


def downloaded_models(cfg: dict[str, Any]) -> list[dict[str, Any]]:
    """The models that take up space, with the bytes that deleting each of them gives back."""
    chosen, found = model_download(cfg), []
    for model, languages, download in model_downloads():
        size = sum(file_size(path) for path in deletable_files(*download) if not path.is_symlink())
        is_complete, is_chosen = has_file(cached_file(*download[:3]), download[3]), download == chosen
        if size and (is_complete or not is_chosen):  # otherwise it is just being downloaded
            found.append({"file": download[2], "model": model, "languages": languages, "size": size, "complete": is_complete, "inUse": is_chosen})
    return found


def delete_model(cfg: dict[str, Any], file: Any) -> None:
    """`file` is only compared with the names we know, never used as a path. The chosen model stays."""
    for _, _, download in model_downloads():
        if download[2] == file and download != model_download(cfg):
            for path in deletable_files(*download): path.unlink(missing_ok=True)


def load_native(path: Path = NATIVE_LIB):
    """ctypes binding of the whisper.cpp shim built by build.sh (speechi_whisper.c)."""
    import ctypes
    lib = ctypes.CDLL(str(path))
    lib.sw_load.argtypes = [ctypes.c_char_p, ctypes.c_int]; lib.sw_load.restype = ctypes.c_void_p
    lib.sw_transcribe.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_int]
    lib.sw_transcribe.restype = ctypes.c_char_p
    lib.sw_free.argtypes = [ctypes.c_void_p]; lib.sw_free.restype = None
    return lib


class WhisperASR:
    """Lazy whisper.cpp (Metal) recognizer; `_ensure` may run on the preload thread, `decode` on the inference thread."""
    def __init__(self, cfg: dict[str, Any], native=None, model_dir: Optional[str] = None):
        self.cfg, self.native, self.model_dir = cfg, native, model_dir
        self.language = "" if cfg["asr_language"] == "auto" else cfg["asr_language"]
        self.ctx = None; self._lock = threading.Lock()

    def _ensure(self) -> None:
        with self._lock:
            if self.ctx is not None: return
            if self.native is None: self.native = load_native()
            model = Path(self.model_dir) / whisper_files(self.cfg["asr_model"])[0] if self.model_dir else downloaded_model(self.cfg)
            ctx = self.native.sw_load(str(model).encode(), 1)
            if not ctx: raise RuntimeError(f"Could not load Whisper model {model}")
            self.ctx = ctx
            atexit.register(self.close)

    def close(self) -> None:
        """Free the native context; ggml's Metal device asserts at process exit if a context is still alive."""
        with self._lock:
            ctx, self.ctx = self.ctx, None
            if ctx is not None: self.native.sw_free(ctx)

    def decode(self, audio: np.ndarray) -> str:
        self._ensure()
        pcm = np.ascontiguousarray(audio, dtype=np.float32)
        with self._lock:
            raw = self.native.sw_transcribe(self.ctx, pcm.ctypes.data, len(pcm), self.language.encode(), WHISPER_MODELS[self.cfg["asr_model"]][2])
        if raw is None: raise RuntimeError("Whisper transcription failed")
        text = raw.decode("utf-8", errors="replace").strip()
        if len(text) > 20_000: raise RuntimeError("Transcription output exceeded 20000 characters")
        return text


def load_tinyasr(path: Path = TINYASR_LIB):
    """ctypes binding of the C API of TinyASR (include/tinyasr.h)."""
    import ctypes
    lib = ctypes.CDLL(str(path)); text, handle, size, number = ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32
    for name, result, *arguments in [
        ("tinyasr_load_file", handle, text, text, text, size), ("tinyasr_load", handle, text, size, text, size, text, size),
        ("tinyasr_set_threads", None, handle, number), ("tinyasr_free", None, handle),
        ("tinyasr_session_new", handle, handle, text, handle, number, ctypes.c_int, text, size),
        ("tinyasr_session_push", text, handle, handle, size), ("tinyasr_session_finish", text, handle), ("tinyasr_session_free", None, handle),
    ]:
        function = getattr(lib, name); function.restype, function.argtypes = result, arguments
    return lib


class TinyASR:
    """TinyASR on the CPU with the model of one language; the same methods as `WhisperASR`.

    It decodes through the library's live session, in pieces of 100 ms: the whole-file pass is 4 times faster but leaves out a passage in
    another language. With `low_cpu` (the 1 below) the session takes half the time for the same text.
    """
    PIECE = SAMPLE_RATE // 10

    def __init__(self, cfg: dict[str, Any]):
        self.cfg, self.language = cfg, cfg["asr_language"]
        self.native = self.models = None; self._lock = threading.Lock()

    def _ensure(self) -> None:
        import ctypes
        with self._lock:
            if self.models is not None: return
            if self.native is None: self.native = load_tinyasr()
            problem = ctypes.create_string_buffer(512); turkish, pauses = TINYASR_LIB.with_name("tr-az.tzf"), TINYASR_LIB.with_name("silero_vad.onnx")
            if model_download(self.cfg) is None:
                models = self.native.tinyasr_load_file(str(turkish).encode(), str(pauses).encode(), problem, len(problem))
            else:
                model, detector = gzip.decompress(downloaded_model(self.cfg).read_bytes()), pauses.read_bytes()
                models = self.native.tinyasr_load(model, len(model), detector, len(detector), problem, len(problem))  # copies both
            if not models: raise RuntimeError(f"Could not load TinyASR: {problem.value.decode(errors='replace')}")
            self.native.tinyasr_set_threads(models, TINYASR_THREADS)
            self.models = models
            atexit.register(self.close)

    def close(self) -> None:
        with self._lock:
            models, self.models = self.models, None
            if models is not None: self.native.tinyasr_free(models)

    def decode(self, audio: np.ndarray) -> str:
        import ctypes
        self._ensure()
        pcm = np.ascontiguousarray(audio, dtype=np.float32); words: list[dict[str, Any]] = []; problem = ctypes.create_string_buffer(512)
        with self._lock:
            session = self.native.tinyasr_session_new(self.models, self.language.encode(), None, 0, 1, problem, len(problem))
            if not session: raise RuntimeError(f"TinyASR transcription failed: {problem.value.decode(errors='replace')}")
            try:
                answers = [self.native.tinyasr_session_push(session, pcm.ctypes.data + start * pcm.itemsize, min(self.PIECE, len(pcm) - start))
                           for start in range(0, len(pcm), self.PIECE)]
                for answer in answers + [self.native.tinyasr_session_finish(session)]:
                    for event in json.loads(answer or b"[]"):
                        if event["type"] == "commit": words += event["words"]
            finally: self.native.tinyasr_session_free(session)
        text = "".join(word["text"] if word.get("join") else " " + word["text"] for word in words).strip()
        # It marks a sentence that goes on after the pause with "..."; the next segment brings the rest.
        text = re.sub(r"(\.\.\.|…)$", "", text)
        if len(text) > 20_000: raise RuntimeError("Transcription output exceeded 20000 characters")
        return text


class SpeechModels:
    """What the inference thread asks for a text."""
    def __init__(self, cfg: dict[str, Any], whisper=None):
        self.whisper = whisper or (TinyASR(cfg) if cfg["asr_model"] == TINYASR else WhisperASR(cfg))
        self.last_engine: Optional[str] = None

    def transcribe(self, wav_path: str) -> tuple[str, str]:
        text = self.whisper.decode(read_wav(wav_path))
        self.last_engine = "tinyasr" if isinstance(self.whisper, TinyASR) else "whisper"
        return text if re.search(r"\w", text) else "", self.whisper.language  # only punctuation is no text

    def preload(self) -> None:
        """Load the selected Whisper model now (hides the one-time Metal warm-up); failures resurface at first decode."""
        try: self.whisper._ensure()
        except Exception as error: note(f"Whisper preload failed: {error_name(error)}")


_microphones: list[Any] = []  # the streams that may still be open


def open_microphone(callback):
    """A stream of 20 ms mono float blocks from the default microphone; `controller.lock` is held.

    PortAudio reads the list of devices only when it starts: after headphones were unplugged it still opens them, and fails
    (PaErrorCode -9986, 2026-12-27). So it starts again here, unless a stream is open: that would close it.
    """
    import sounddevice as sd
    _microphones[:] = [stream for stream in _microphones if not stream.closed]
    if not _microphones: sd._terminate(); sd._initialize()
    stream = sd.InputStream(samplerate=SAMPLE_RATE, channels=1, dtype="float32", blocksize=320, latency="low", callback=callback)
    _microphones.append(stream)
    return stream


class CaptureSession:
    SENTINEL = object()
    def __init__(self, controller: "Controller", job: dict[str, Any]):
        self.controller, self.job = controller, job
        self.blocks: queue.Queue[Any] = queue.Queue(maxsize=controller.cfg["capture_queue_blocks"])
        self.segmenter = Segmenter(controller.cfg); self.overflow = threading.Event()
        self.stopping = threading.Event(); self.stream = None
        self.live_sent = False; self.seen_samples = 0
        self.thread = threading.Thread(target=self._run, name="speechi-capture", daemon=True)

    def start(self) -> None:
        self.stream = open_microphone(self._callback)
        self.thread.start()
        self.stream.start()

    def _callback(self, indata, frames, time_info, status) -> None:
        if not self.stopping.is_set():
            try: self.blocks.put_nowait(indata[:, 0].copy())
            except queue.Full: self.overflow.set()

    def _announce_live(self, block: np.ndarray) -> None:
        """Once: the microphone delivers sound, or 450 ms passed (a muted input stays at zero)."""
        if self.live_sent: return
        self.seen_samples += len(block)
        if float(np.max(np.abs(block))) > 1e-5 or self.seen_samples >= int(.45 * SAMPLE_RATE):
            self.live_sent = True
            self.controller.sink.send({"event": "capture_live", "jobId": self.job["jobId"]})

    def stop(self) -> None:
        if self.stopping.is_set(): return
        self.stopping.set()
        if self.stream: self.stream.stop(); self.stream.close(); self.stream = None
        try: self.blocks.put(self.SENTINEL, timeout=1)
        except queue.Full: self.overflow.set()

    def _run(self) -> None:
        with wave.open(self.job["rawAudioPath"], "wb") as raw:
            raw.setnchannels(1); raw.setsampwidth(2); raw.setframerate(SAMPLE_RATE)
            while True:
                if self.overflow.is_set():
                    self.stopping.set()
                    if self.stream:
                        self.stream.stop(); self.stream.close(); self.stream = None
                    self.controller.capture_failed(self.job["jobId"], "Capture queue overflowed; recording is incomplete"); return
                try: block = self.blocks.get(timeout=.1)
                except queue.Empty: continue
                if block is self.SENTINEL: break
                self._announce_live(block)
                raw.writeframes((np.clip(block, -1, 1) * 32767).astype("<i2").tobytes())
                for item in self.segmenter.feed(block): self.controller.segment_captured(self.job["jobId"], *item)
            for item in self.segmenter.finish(): self.controller.segment_captured(self.job["jobId"], *item)
        self.controller.capture_completed(self.job["jobId"])


class MicrophoneSource:
    """Feeds 20 ms mono float blocks to `on_block`, with the same stream settings as `CaptureSession`."""
    def __init__(self, on_block):
        self.on_block, self.stream = on_block, None

    def start(self) -> None:
        self.stream = open_microphone(self._callback)
        self.stream.start()

    def _callback(self, indata, frames, time_info, status) -> None:
        self.on_block(indata[:, 0].copy())

    def stop(self) -> None:
        if self.stream: self.stream.stop(); self.stream.close(); self.stream = None


def command_text(text: str) -> str:
    """Whisper output for command mode; "" for the known subtitle hallucination and for text without a letter or digit."""
    if re.sub(r"[\W_]+", "", text.lower()) in {"", "altyazımk"}: return ""
    return text


class CommandSession:
    """Voice command mode: live partials and one final per utterance; nothing is written to disk.

    Lock order: `controller.lock`, then `cond`. The stream opens and closes under `controller.lock`, because PortAudio
    open/close is not thread-safe and dictation does it there. `cond` guards all state below and is held while a text
    event is sent, so no partial can follow its final and nothing can follow `off`.
    """
    def __init__(self, controller: "Controller", source_factory=MicrophoneSource, clock=time.monotonic):
        self.controller, self.clock = controller, clock
        self.cfg = {**controller.cfg, "silence_seconds": controller.cfg["command_silence_seconds"],
                    "soft_silence_seconds": 0.4, "soft_after_seconds": 3.0}
        self.blocks: queue.Queue[np.ndarray] = queue.Queue(maxsize=controller.cfg["capture_queue_blocks"])
        self.source = source_factory(self._on_block)
        self.cond = threading.Condition(); self.ended = False; self.parent = os.getppid()
        self.segmenter = Segmenter(self.cfg)
        self.finals: deque[tuple[int, np.ndarray, bool]] = deque()  # utterance, audio, partial shown
        self.utterance, self.shown = 1, False  # the open (or next) utterance
        self.partial_voiced, self.next_partial = 0, 0.0

    def start(self) -> None:
        self.source.start()
        self.last_block = self.last_speech = self.clock()
        threading.Thread(target=self._run, name="speechi-command-capture", daemon=True).start()
        threading.Thread(target=self._decode_loop, name="speechi-command-decode", daemon=True).start()

    def end(self, reason: str) -> None:
        with self.controller.lock:
            with self.cond:
                if self.ended: return
                self.ended = True; self.cond.notify_all()
            self.source.stop()
            self.controller.command = None
            self.controller.command_state("off", reason)

    def touch(self) -> None:
        """A task of the app is running: the idle timer counts it as speech."""
        with self.cond: self.last_speech = self.clock()

    def _on_block(self, block: np.ndarray) -> None:
        try: self.blocks.put_nowait(block)
        except queue.Full: pass

    def _run(self) -> None:
        while True:
            try: block = self.blocks.get(timeout=.1)
            except queue.Empty: block = None
            with self.cond:
                if self.ended: return
                reason = self._step(block)
                self.cond.notify_all()
            if reason: self.end(reason); return

    def _step(self, block: Optional[np.ndarray]) -> Optional[str]:
        now = self.clock()
        if block is not None: self.last_block = now
        if self.controller.active_job_id:  # dictation has priority
            self._discard_all(); self.last_speech = now
        elif block is not None: self._feed(block)
        if os.getppid() != self.parent: return "parent_gone"
        if now - self.last_block >= COMMAND_STALL_SECONDS: return "audio_stalled"
        if now - self.last_speech >= COMMAND_IDLE_SECONDS and not self.shown: return "idle"  # never mid-sentence
        return None

    def _feed(self, block: np.ndarray) -> None:
        for audio, hard_cut, *_ in self.segmenter.feed(block):
            self.controller.sink.send({"event": "command_cut", "kind": self.segmenter.last_cut_kind,
                                       "seconds": round(len(audio) / SAMPLE_RATE, 1)})  # for engine.log; never text
            if hard_cut: self._send_text("command_final", self.utterance, "")  # 20 s without a pause is noise
            else:
                self.finals.append((self.utterance, audio, self.shown))
                if self.shown: self.last_speech = self.clock()
            self._next_utterance()

    def _next_utterance(self) -> None:
        self.utterance += 1; self.shown = False; self.partial_voiced = 0

    def _discard_all(self) -> None:
        if not self.finals and not self.segmenter.active: return
        for utterance, _, shown in [*self.finals, (self.utterance, None, self.shown)]:
            if shown: self._send_text("command_final", utterance, "")
        self.finals.clear(); self.segmenter = Segmenter(self.cfg); self._next_utterance()

    def _send_text(self, event: str, utterance: int, text: str) -> None:
        self.controller.sink.send({"event": event, "utteranceId": utterance, "text": text})

    def _next_decode(self) -> Optional[tuple[int, np.ndarray, bool]]:
        """Waiting finals in order; otherwise the open segment, at most every 0.5 s and only after new voice."""
        if self.controller.active_job_id: return None
        if self.finals: return (*self.finals.popleft()[:2], True)
        segment, now = self.segmenter, self.clock()
        if not segment.active or segment.voiced < segment.minimum: return None
        if segment.voiced <= self.partial_voiced or now < self.next_partial: return None
        self.partial_voiced = segment.voiced; self.next_partial = now + COMMAND_PARTIAL_SECONDS
        return self.utterance, np.concatenate(segment.parts), False

    def _decode_loop(self) -> None:
        while True:
            with self.cond:
                while not self.ended and not (work := self._next_decode()): self.cond.wait()
                if self.ended: return
            utterance, audio, final = work
            try: text = command_text(self.controller.models.whisper.decode(audio))
            except Exception as error:
                note(f"command decode failed: {error_name(error)}")
                self.end("decode_failed"); return
            with self.cond:
                if self.ended: return
                if final:
                    self._send_text("command_final", utterance, text)
                    if text: self.last_speech = self.clock()
                elif text and utterance == self.utterance:
                    self._send_text("command_partial", utterance, text); self.shown = True


class Controller:
    def __init__(self, cfg: dict[str, Any], sink: EventSink, models=None, capture_factory=CaptureSession,
                 command_factory=CommandSession, is_app_start: bool = False):
        self.is_app_start = is_app_start  # not when only the engine starts again, after a crash or new settings: then the user may still want a Retry
        self.cfg, self.sink, self.models = cfg, sink, models or SpeechModels(cfg)
        self.capture_factory, self.store = capture_factory, JobStore(cfg["jobs_root"])
        self.command_factory = command_factory; self.command: Optional[CommandSession] = None
        self.tasks: queue.Queue[tuple[str, int]] = queue.Queue(maxsize=32)
        self.capture = None; self.active_job_id: Optional[str] = None; self.lock = threading.RLock()
        threading.Thread(target=self._inference_loop, name="speechi-inference", daemon=True).start()

    def error(self, message: str, code: str, stage: str, job_id=None, segment_id=None, recoverable=False) -> None:
        event = {"event": "error", "error": message, "code": code, "stage": stage, "recoverable": recoverable}
        if job_id: event["jobId"] = job_id
        if segment_id is not None: event["segmentId"] = segment_id
        self.sink.send(event)

    def start(self) -> None:
        with self.lock:
            if self.active_job_id: self.error("A job is already active", "busy", "protocol", self.active_job_id); return
            job = self.store.create(self.cfg["keep_recordings"])
            self.active_job_id = job["jobId"]
            self.capture = self.capture_factory(self, job)
            try: self.capture.start()
            except Exception as exc:
                failed_capture, self.capture = self.capture, None
                failed_capture.stop(); job["retryable"] = False
                self._fail(job, "capture", f"Recording failed: {exc}", None, False); return
        self.sink.send({"event": "status", "status": "recording", "jobId": job["jobId"]})

    def stop(self) -> None:
        with self.lock:
            if not self.active_job_id or not self.capture: self.error("No recording is active", "not_recording", "protocol"); return
            capture, self.capture, job_id = self.capture, None, self.active_job_id; capture.stop()
            with self.store.lock:  # a job without speech is finished, and perhaps deleted, by the capture thread right now
                job = self.store.load(job_id)
                if job: job["deadlineAt"] = time.time() + self.cfg["deadline_seconds"]; self.store.save(job)
        self.sink.send({"event": "status", "status": "processing", "jobId": job_id})

    def file(self, path_text: Any) -> None:
        with self.lock:
            if self.active_job_id: self.error("A job is already active", "busy", "protocol", self.active_job_id); return
            path = Path(os.path.expanduser(str(path_text)))
            try:
                with wave.open(str(path), "rb") as source:
                    if (source.getnchannels(), source.getsampwidth(), source.getframerate()) != (1, 2, SAMPLE_RATE):
                        raise ValueError("WAV must be mono 16-bit PCM at 16000 Hz")
            except (OSError, EOFError, wave.Error, ValueError) as exc:
                self.error(f"Audio file failed: {exc}", "invalid_audio_file", "capture"); return
            job = self.store.create(self.cfg["keep_recordings"])
            self.active_job_id = job["jobId"]
            job["deadlineAt"] = time.time() + self.cfg["deadline_seconds"]; self.store.save(job)
            shutil.copyfile(path, job["rawAudioPath"]); segmenter = Segmenter(self.cfg)
            self.sink.send({"event": "status", "status": "processing", "jobId": job["jobId"], "source": "file"})
            with wave.open(str(path), "rb") as source:
                while True:
                    pcm = source.readframes(1600)
                    if not pcm: break
                    audio = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768
                    for item in segmenter.feed(audio): self.segment_captured(job["jobId"], *item)
            for item in segmenter.finish(): self.segment_captured(job["jobId"], *item)
            self.capture_completed(job["jobId"])

    def cancel(self) -> None:
        with self.lock:
            job = self.store.load(self.active_job_id or ""); capture, self.capture = self.capture, None
            if not job: self.error("No job is active", "no_active_job", "protocol"); return
            job["cancelled"] = True; job["captureComplete"] = True; job["status"] = "cancelled"
            self.store.save(job); self.active_job_id = None
        if capture: capture.stop()
        self.sink.send({"event": "status", "status": "cancelled", "jobId": job["jobId"]})

    def retry(self, job_id: Optional[str]) -> None:
        with self.lock:
            if self.active_job_id: self.error("A job is already active", "busy", "protocol", self.active_job_id); return
            job = self.store.load(job_id) if job_id else next(iter(self.store.recoverable()), None)
            if not job or job.get("status") not in {"failed", "interrupted"} or job.get("retryable") is False:
                self.error("Recoverable job not found", "not_recoverable", "protocol", job_id); return
            if not job.get("captureComplete"):
                try: self._recover_raw_tail(job)
                except Exception as exc:
                    job["retryable"] = False
                    self._fail(job, "recovery", f"Raw audio recovery failed: {exc}", None, False); return
            job["captureComplete"] = True; job["status"] = "processing"; job["cancelled"] = False
            job["errors"] = []; job["deadlineAt"] = time.time() + self.cfg["deadline_seconds"]
            for segment in job["segments"]:
                segment.pop("error", None)
                segment["stage"] = "done" if segment.get("sourceText") else "captured"
            self.store.save(job); self.active_job_id = job["jobId"]
            missing = [s["segmentId"] for s in job["segments"] if s["stage"] != "done"]
            self._pump(job)
        self.sink.send({"event": "status", "status": "retrying", "jobId": job["jobId"], "pendingSegments": len(missing)})
        if not missing: self._finalize(job)

    def segment_captured(self, job_id: str, audio: np.ndarray, hard_cut: bool, overlap: bool,
                         start_frame: Optional[int] = None, end_frame: Optional[int] = None,
                         schedule: bool = True) -> None:
        with self.store.lock:
            job = self.store.load(job_id)
            if not job or job.get("cancelled"): return
            segment_id = len(job["segments"]); path = self.store.root / job_id / f"segment-{segment_id:04d}.wav"
            write_wav(path, audio)
            job["segments"].append({"segmentId": segment_id, "audioPath": str(path), "stage": "captured",
                                    "hardCut": hard_cut, "overlapWithPrevious": overlap,
                                    "rawStartFrame": start_frame, "rawEndFrame": end_frame})
            self.store.save(job)
        self.sink.send({"event": "segment", "stage": "captured", "jobId": job_id, "segmentId": segment_id, "hardCut": hard_cut})
        if schedule: self._pump(job)
        self.sink.send({"event": "queue", "jobId": job_id, "pending": self.tasks.qsize()})

    def _pump(self, job: dict[str, Any]) -> None:
        with self.store.lock:
            changed = False
            for segment in job["segments"]:
                if segment.get("stage") != "captured": continue
                try: self.tasks.put_nowait((job["jobId"], segment["segmentId"]))
                except queue.Full: break
                segment["stage"] = "queued"; changed = True
            if changed: self.store.save(job)

    def _recover_raw_tail(self, job: dict[str, Any]) -> None:
        """Append only raw audio not represented by persisted segment checkpoints."""
        segments = job["segments"]
        if segments and segments[-1].get("rawEndFrame") is None:
            raise RuntimeError("segment predates raw-frame recovery metadata")
        last_end = int(segments[-1]["rawEndFrame"]) if segments else 0
        start = max(0, last_end - int(self.cfg["overlap_seconds"] * SAMPLE_RATE))
        segmenter = Segmenter(self.cfg, base_frame=start); first = True
        with wave.open(job["rawAudioPath"], "rb") as source:
            if (source.getnchannels(), source.getsampwidth(), source.getframerate()) != (1, 2, SAMPLE_RATE):
                raise ValueError("raw WAV format is not recoverable")
            source.setpos(min(start, source.getnframes()))
            while True:
                pcm = source.readframes(1600)
                if not pcm: break
                audio = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768
                for item in segmenter.feed(audio):
                    values = list(item); values[2] = values[2] or (first and start < last_end)
                    self.segment_captured(job["jobId"], *values, schedule=False); first = False
            for item in segmenter.finish():
                values = list(item); values[2] = values[2] or (first and start < last_end)
                self.segment_captured(job["jobId"], *values, schedule=False); first = False

    def capture_completed(self, job_id: str) -> None:
        with self.store.lock:
            job = self.store.load(job_id)
            if not job or job.get("status") == "cancelled": return
            job["captureComplete"] = True
            if job.get("status") != "failed": job["status"] = "processing"
            self.store.save(job)
            if job.get("status") == "failed":
                self.capture = None
                if self.active_job_id == job_id: self.active_job_id = None
                return
        self._pump(job); self._finalize(job)

    def capture_failed(self, job_id: str, message: str) -> None:
        job = self.store.load(job_id)
        if job:
            job["captureComplete"] = False; job["retryable"] = False; self.capture = None
            self._fail(job, "capture", message, None, False)

    def _expired(self, job: dict[str, Any]) -> bool:
        deadline = job.get("deadlineAt")
        return bool(deadline and time.time() > deadline)

    def _inference_loop(self) -> None:
        while True:
            try: job_id, segment_id = self.tasks.get(timeout=IDLE_POLL_SECONDS)
            except queue.Empty: self.clean_up(); continue
            job = self.store.load(job_id)
            if not job or job.get("cancelled") or job.get("status") == "failed": continue
            try:
                if self._expired(job): raise TimeoutError("Job deadline exceeded")
                segment = job["segments"][segment_id]
                if not segment.get("sourceText"):
                    text, language = self.models.transcribe(segment["audioPath"])
                    engine = getattr(self.models, "last_engine", None)
                    if job.get("cancelled"): raise InterruptedError("Job cancelled")
                    if self._expired(job): raise TimeoutError("Job deadline exceeded")
                    with self.store.lock:
                        segment["sourceText"], segment["sourceLanguage"], segment["stage"] = text, language, "transcribed"
                        if engine: segment["engine"] = engine
                        self.store.save(job)
                    event = {"event": "segment", "stage": "transcribed", "jobId": job_id,
                             "segmentId": segment_id, "sourceText": text, "sourceLanguage": language}
                    if engine: event["engine"] = engine
                    self.sink.send(event)
                with self.store.lock:
                    segment["stage"] = "done"; self.store.save(job)
            except InterruptedError:
                continue
            except Exception as exc:
                self._fail(job, "transcription", str(exc), segment_id)
            self._pump(job); self._finalize(job)
            self.sink.send({"event": "queue", "jobId": job_id, "pending": self.tasks.qsize()})

    def _fail(self, job: dict[str, Any], stage: str, message: str, segment_id: Optional[int], recoverable=True) -> None:
        capture_to_stop = None
        with self.store.lock:
            error = {"stage": stage, "message": message, "segmentId": segment_id, "at": time.time()}
            job["errors"].append(error); job["status"] = "failed"
            if segment_id is not None: job["segments"][segment_id]["stage"] = "failed"; job["segments"][segment_id]["error"] = error
            self.store.save(job)
            if self.active_job_id == job["jobId"] and self.capture is None: self.active_job_id = None
            elif self.active_job_id == job["jobId"] and not job.get("captureComplete"):
                capture_to_stop = self.capture
        if capture_to_stop: capture_to_stop.stop()
        self.error(message, f"{stage}_failed", stage, job["jobId"], segment_id, recoverable)

    def _finalize(self, job: dict[str, Any]) -> None:
        with self.store.lock:
            if job.get("status") in {"failed", "cancelled", "completed"} or not job.get("captureComplete"): return
            if any(segment.get("stage") != "done" for segment in job["segments"]): return
            source = ""
            for segment in job["segments"]:
                source = merge_with_known_overlap(source, segment.get("sourceText", ""), segment.get("overlapWithPrevious", False))
            if len(source) > self.cfg["max_result_chars"]: self._fail(job, "output", "Final result exceeds configured limit", None); return
            result = polish_text(source, "" if self.cfg["asr_language"] == "auto" else self.cfg["asr_language"])
            job["sourceTranscript"] = source; job["result"] = result
            job["status"] = "completed"; self.store.save(job)
            if self.active_job_id == job["jobId"]: self.active_job_id = None
        self.sink.send({"event": "result", "result": result, "sourceTranscript": source, "jobId": job["jobId"]})
        self.store.discard(job)  # unless it is one to keep

    def clean_up(self, is_app_start: bool = False) -> None:
        """What failed, was cancelled or broke off while recordings are not kept: gone at the next start of the app, or a day after it was made."""
        with self.lock: self.store.delete_unkept(float("inf") if is_app_start else time.time() - UNKEPT_SECONDS, self.active_job_id)

    def leftovers(self) -> list[dict[str, Any]]:
        """The jobs of earlier runs that Retry can take, after those not to be kept are deleted."""
        found = self.store.recoverable(); self.clean_up(self.is_app_start); self.is_app_start = False
        return [job for job in found if (self.store.root / job["jobId"] / "job.json").exists()]

    def command_state(self, state: str, reason: str) -> None:
        self.sink.send({"event": "command_state", "state": state, "reason": reason})

    def command_start(self) -> None:
        with self.lock:
            if not self.command:
                session = self.command_factory(self)
                try: session.start()
                except Exception as exc:
                    note(f"command microphone failed: {error_name(exc)}")
                    session.source.stop(); self.command_state("off", "mic_failed"); return
                self.command = session
            self.command_state("on", "user")

    def command_stop(self, reason: str = "user") -> None:
        with self.lock:
            if self.command: self.command.end(reason)
            else: self.command_state("off", reason)

    def command_touch(self) -> None:
        with self.lock:
            if self.command: self.command.touch()

    def announce_ready(self) -> None:
        self.sink.send({"event": "status", "status": "ready"})
        available = self.leftovers()
        if available:
            job = available[0]; self.sink.send({"event": "recovery_available", "jobId": job["jobId"], "updatedAt": job["updatedAt"]})

    def handle(self, command: dict[str, Any]) -> None:
        name = command.get("cmd")
        if name == "start": self.start()
        elif name == "stop": self.stop()
        elif name == "file": self.file(command.get("path", ""))
        elif name == "cancel": self.cancel()
        elif name in {"retry", "resume"}: self.retry(command.get("jobId"))
        elif name == "command_start": self.command_start()
        elif name == "command_stop": self.command_stop()
        elif name == "command_touch": self.command_touch()
        else: self.error(f"Unknown command: {name}", "invalid_command", "protocol")


def read_json_line(stream, sink: EventSink, required=False) -> Optional[dict[str, Any]]:
    data = stream.readline(MAX_INPUT_LINE_BYTES + 1)
    if not data:
        if required: sink.send({"event": "error", "error": "Missing configuration", "code": "missing_config", "stage": "protocol", "recoverable": False})
        return None
    if len(data) > MAX_INPUT_LINE_BYTES and not data.endswith(b"\n"):
        while data and not data.endswith(b"\n"): data = stream.readline(MAX_INPUT_LINE_BYTES + 1)
        sink.send({"event": "error", "error": "Input line exceeds 65536 bytes", "code": "input_too_large", "stage": "protocol", "recoverable": False}); return {}
    try: value = json.loads(data)
    except (UnicodeDecodeError, json.JSONDecodeError):
        sink.send({"event": "error", "error": "Invalid JSON", "code": "invalid_json", "stage": "protocol", "recoverable": False}); return {}
    if not isinstance(value, dict):
        sink.send({"event": "error", "error": "JSON command must be an object", "code": "invalid_json_type", "stage": "protocol", "recoverable": False}); return {}
    return value


class SpeechModel:
    """Makes the chosen speech model available: `ready` at once when it is there, otherwise after its download."""
    def __init__(self, controller: Controller):
        self.controller, self.sink = controller, controller.sink
        self.thread: Optional[threading.Thread] = None

    def start(self) -> None:
        if has_speech_model(self.controller.cfg):
            self.controller.announce_ready()
            threading.Thread(target=self.controller.models.preload, name="speechi-whisper-preload", daemon=True).start()
        elif not (self.thread and self.thread.is_alive()):
            self.controller.leftovers()  # deletes what is not to be kept also when there will be no model
            self.thread = threading.Thread(target=self._download, name="speechi-model-download", daemon=True); self.thread.start()

    def tell_downloaded(self, delete: Any = None) -> None:
        """The list for the app, after deleting the file `delete`."""
        try:
            if delete is not None: delete_model(self.controller.cfg, delete)
        except OSError as error: note(f"a speech model was not deleted: {error_name(error)}")
        self.sink.send({"event": "models", "models": downloaded_models(self.controller.cfg)})

    def _download(self) -> None:
        download = model_download(self.controller.cfg)
        self.sink.send({"event": "model", "state": "downloading", "total": download[3]})  # before the slow first import of what downloads
        try:
            fetch_file(*download, lambda done: self.sink.send({"event": "model_progress", "done": done, "total": download[3]}))
        except Exception as error:
            note(f"speech model download failed: {error_name(error)}")
            self.sink.send({"event": "model", "state": "failed", "error": download_problem(error)}); return
        self.sink.send({"event": "model", "state": "downloaded"})
        self.start()


def main() -> int:
    sink = EventSink(log_path=Path(os.path.expanduser("~/.speechi/engine.log")))
    raw = read_json_line(sys.stdin.buffer, sink, required=True)
    if not raw: return 2
    cfg = normalized_config(raw); sink.logs_texts = cfg["keep_recordings"]
    controller = Controller(cfg, sink, is_app_start=sys.argv[1:] == ["--app-start"])
    speech_model = SpeechModel(controller); speech_model.start()
    while True:
        command = read_json_line(sys.stdin.buffer, sink)
        if command is None:
            if controller.command: controller.command_stop("parent_gone")  # no decode may restart while atexit frees Whisper
            return 0
        if command.get("cmd") == "download_model": speech_model.start()  # again, after a failure
        elif command.get("cmd") == "models": speech_model.tell_downloaded()
        elif command.get("cmd") == "delete_model": speech_model.tell_downloaded(delete=command.get("file"))
        elif command: controller.handle(command)


if __name__ == "__main__":
    threading.excepthook = lambda args: note(f"{args.thread.name if args.thread else 'a thread'} stopped by {error_name(args.exc_value)}")
    raise SystemExit(main())
