import io
import json
import os
import sys
import tempfile
import threading
import time
import unittest
import wave
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "engine"))
import speechi_engine as engine


class Sink:
    def __init__(self):
        self.events = []
        self.lock = threading.Lock()

    def send(self, event):
        with self.lock:
            self.events.append(event)

    def wait(self, event, timeout=3):
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self.lock:
                found = [item for item in self.events if item.get("event") == event]
            if found:
                return found[-1]
            time.sleep(.01)
        self.fail_dump(event)

    def fail_dump(self, event):
        raise AssertionError(f"event {event!r} not received: {self.events!r}")


class FakeModels:
    def __init__(self, fails=False):
        self.asr_calls = 0
        self.fails = fails

    def transcribe(self, path):
        if self.fails:
            self.fails = False
            raise RuntimeError("transcription exploded")
        self.asr_calls += 1
        return f"source {self.asr_calls}", ""


class BlockingModels(FakeModels):
    def __init__(self):
        super().__init__(); self.started = threading.Event(); self.release = threading.Event()

    def transcribe(self, path):
        self.started.set(); self.release.wait(2)
        return "must not commit", ""


class FakeWhisper:
    def __init__(self, text, language="tr"):
        self.text, self.language, self.calls = text, language, 0

    def decode(self, audio):
        self.calls += 1
        return self.text


class FakeNative:
    """Stands in for the ctypes-loaded whisper.cpp shim."""
    def __init__(self, text=b" merhaba ", load_ok=True):
        self.text, self.load_ok, self.loads, self.calls, self.freed = text, load_ok, [], [], []

    def sw_load(self, path, use_gpu):
        self.loads.append((path, use_gpu))
        return 1234 if self.load_ok else None

    def sw_free(self, ctx):
        self.freed.append(ctx)

    def sw_transcribe(self, ctx, pcm, n, language, threads):
        self.calls.append((ctx, n, language, threads))
        return self.text


class DummyCapture:
    def __init__(self, controller, job):
        self.controller, self.job, self.stopped = controller, job, False

    def start(self):
        pass

    def stop(self):
        self.stopped = True


def make_wav(path, seconds=1.0, amplitude=.1):
    samples = np.full(int(engine.SAMPLE_RATE * seconds), amplitude, dtype=np.float32)
    engine.write_wav(path, samples)


class EngineTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.cfg = engine.normalized_config({"jobsPath": str(self.root)})
        self.wav = self.root / "input.wav"
        make_wav(self.wav)

    def tearDown(self):
        self.temp.cleanup()

    def controller(self, models=None, capture_factory=DummyCapture):
        sink = Sink()
        return engine.Controller(self.cfg, sink, models or FakeModels(), capture_factory), sink

    def test_config_defaults_and_legacy_values_migrate_safely(self):
        defaults = engine.normalized_config({})
        self.assertEqual(defaults["asr_model"], "csukuangfj/sherpa-onnx-whisper-turbo")
        small = engine.normalized_config({"asrModel": "csukuangfj/sherpa-onnx-whisper-small"})
        self.assertEqual(small["asr_model"], "csukuangfj/sherpa-onnx-whisper-small")
        large = engine.normalized_config({"asrModel": "openai/whisper-large-v3"})
        self.assertEqual(large["asr_model"], "openai/whisper-large-v3")
        tiny = engine.normalized_config({"asrModel": "csukuangfj/sherpa-onnx-whisper-tiny"})
        self.assertEqual(tiny["asr_model"], "csukuangfj/sherpa-onnx-whisper-tiny")
        self.assertEqual((defaults["silence_seconds"], defaults["pre_roll_seconds"], defaults["tail_seconds"]), (1.2, .5, .4))
        self.assertEqual(defaults["capture_queue_blocks"], 320)
        self.assertEqual(defaults["command_silence_seconds"], .7)
        self.assertEqual(engine.normalized_config({"commandSilenceSeconds": .1})["command_silence_seconds"], .3)
        self.assertEqual(defaults["asr_language"], "tr")
        legacy = engine.normalized_config({
            "asrModel": "Qwen/Qwen3-ASR-1.7B", "asrLanguage": "Turkish",
            "asrContext": "Speechi, Qwen3-ASR", "translationModel": "old-translator", "translateLang": "German",
            "targetLanguageCode": "de", "translationInputTokens": "many", "hotkey": ["control"], "backend": None,
        })
        self.assertEqual(legacy["asr_model"], defaults["asr_model"])
        self.assertEqual(legacy["asr_language"], "tr")
        self.assertEqual({**legacy, "jobs_root": None}, {**defaults, "jobs_root": None})  # no old key changes anything
        self.assertEqual(engine.normalized_config({"asrLanguage": "AUTO"})["asr_language"], "auto")
        self.assertEqual(engine.normalized_config({"asrLanguage": "en"})["asr_language"], "en")
        self.assertEqual(engine.normalized_config({"asrLanguage": "fil"})["asr_language"], "tr")

    def test_segment_boundaries_no_speech_and_known_overlap_merge(self):
        cfg = dict(self.cfg)
        cfg.update(max_segment_seconds=1, overlap_seconds=.2, min_speech_seconds=.1,
                   silence_seconds=.3, pre_roll_seconds=0)
        segmenter = engine.Segmenter(cfg)
        self.assertEqual(segmenter.feed(np.zeros(engine.SAMPLE_RATE)), [])
        self.assertEqual(segmenter.finish(), [])
        output = []
        for _ in range(12):
            output += segmenter.feed(np.full(1600, .1, np.float32))
        output += segmenter.finish()
        self.assertTrue(output[0][1])
        self.assertTrue(output[1][2])
        self.assertEqual(engine.merge_with_known_overlap("one two three", "two three four", True), "one two three four")
        self.assertEqual(engine.merge_with_known_overlap("repeat phrase", "repeat phrase", False), "repeat phrase repeat phrase")

    def test_near_limit_quiet_run_is_preferred_over_hard_cut(self):
        cfg = dict(self.cfg); cfg.update(max_segment_seconds=20, overlap_seconds=.35,
                                         min_speech_seconds=.1, silence_seconds=.75, pre_roll_seconds=0)
        audio = np.full(20 * engine.SAMPLE_RATE, .1, np.float32)
        audio[int(19.2 * engine.SAMPLE_RATE):int(19.62 * engine.SAMPLE_RATE)] = 0
        segmenter = engine.Segmenter(cfg); output = []
        for offset in range(0, len(audio), 1600): output += segmenter.feed(audio[offset:offset + 1600])
        self.assertEqual(len(output), 1)
        self.assertFalse(output[0][1])
        self.assertLess(output[0][4], 20 * engine.SAMPLE_RATE)

    def test_file_is_transcribed_once(self):
        models = FakeModels(); controller, sink = self.controller(models)
        controller.file(str(self.wav))
        result = sink.wait("result")
        self.assertEqual(result["result"], "Source 1.")
        self.assertEqual(result["sourceTranscript"], "source 1")
        self.assertEqual(models.asr_calls, 1)

    def test_no_speech_is_empty_success_without_inference(self):
        make_wav(self.wav, amplitude=0)
        models = FakeModels(); controller, sink = self.controller(models)
        controller.file(str(self.wav))
        self.assertEqual(sink.wait("result")["result"], "")
        self.assertEqual(models.asr_calls, 0)

    def test_a_job_of_a_version_that_translated_opens_and_gives_its_transcript(self):
        for number, segment in enumerate([{"stage": "failed", "sourceText": "eski metin"}, {"stage": "queued"}]):
            with self.subTest(segment=segment):
                folder = self.root / f"{number:032x}"; folder.mkdir(); make_wav(folder / "segment-0000.wav")
                (folder / "job.json").write_text(json.dumps({
                    "version": 1, "jobId": folder.name, "mode": "translate", "targetLanguageCode": "en", "targetLanguageName": "English",
                    "status": "failed", "createdAt": 1, "updatedAt": time.time() + number, "captureComplete": True, "cancelled": False,
                    "errors": [{"stage": "translation", "message": "x"}], "rawAudioPath": str(folder / "raw.wav"),
                    "segments": [{"segmentId": 0, "audioPath": str(folder / "segment-0000.wav"), "hardCut": False,
                                  "overlapWithPrevious": False, "rawStartFrame": 0, "rawEndFrame": 16000, **segment}]}))
                controller, sink = self.controller(); controller.announce_ready()
                self.assertEqual(sink.wait("recovery_available")["jobId"], folder.name)
                controller.retry(folder.name)
                self.assertEqual(sink.wait("result")["result"], "Eski metin." if number == 0 else "Source 1.")

    def test_protocol_invalid_command_and_start_while_busy(self):
        controller, sink = self.controller()
        controller.handle({"cmd": "wat"})
        controller.start()
        controller.start()
        codes = [event.get("code") for event in sink.events]
        self.assertIn("invalid_command", codes)
        self.assertIn("busy", codes)
        controller.cancel()
        self.assertEqual(sink.events[-1]["status"], "cancelled")

    def test_input_limit_invalid_json_and_output_limit(self):
        sink = Sink()
        data = io.BytesIO(b"x" * (engine.MAX_INPUT_LINE_BYTES + 1) + b"\n")
        self.assertEqual(engine.read_json_line(data, sink), {})
        self.assertEqual(sink.events[-1]["code"], "input_too_large")
        self.cfg["max_result_chars"] = 2
        controller, sink = self.controller(FakeModels())
        controller.file(str(self.wav))
        self.assertEqual(sink.wait("error")["stage"], "output")
        self.assertFalse(any(item["event"] == "result" for item in sink.events))

    def test_deadline_fails_without_result_and_retry_gets_new_deadline(self):
        self.cfg["deadline_seconds"] = 0
        controller, sink = self.controller(FakeModels())
        controller.file(str(self.wav))
        failed = sink.wait("error")
        self.assertIn("deadline", failed["error"].lower())
        self.cfg["deadline_seconds"] = 30
        controller.retry(failed["jobId"])
        self.assertEqual(sink.wait("result")["result"], "Source 1.")

    def test_persisted_processing_job_resumes(self):
        first, _ = self.controller(FakeModels())
        job = first.store.create()
        segment_path = self.root / job["jobId"] / "segment-0000.wav"
        make_wav(segment_path)
        job["segments"].append({"segmentId": 0, "audioPath": str(segment_path), "stage": "captured",
                                "hardCut": False, "overlapWithPrevious": False})
        job["status"] = "processing"; job["captureComplete"] = True; first.store.save(job)
        models = FakeModels(); resumed, sink = self.controller(models)
        resumed.announce_ready()
        self.assertEqual(sink.events[-1]["event"], "recovery_available")
        resumed.retry(job["jobId"])
        self.assertEqual(sink.wait("result")["result"], "Source 1.")

    def test_interrupted_capture_recovers_only_raw_tail(self):
        self.cfg.update(min_speech_seconds=.1, silence_seconds=.2, pre_roll_seconds=0, overlap_seconds=.1)
        first, _ = self.controller(FakeModels())
        job = first.store.create()
        raw = np.concatenate([np.full(int(.8 * engine.SAMPLE_RATE), .1, np.float32),
                              np.zeros(int(.3 * engine.SAMPLE_RATE), np.float32),
                              np.full(int(.8 * engine.SAMPLE_RATE), .1, np.float32)])
        engine.write_wav(Path(job["rawAudioPath"]), raw)
        segment_path = self.root / job["jobId"] / "segment-0000.wav"
        engine.write_wav(segment_path, raw[:int(1.1 * engine.SAMPLE_RATE)])
        job["segments"].append({"segmentId": 0, "audioPath": str(segment_path), "stage": "done",
                                "sourceText": "already", "sourceLanguage": "turkish", "hardCut": False,
                                "overlapWithPrevious": False, "rawStartFrame": 0,
                                "rawEndFrame": int(1.1 * engine.SAMPLE_RATE)})
        job["status"] = "recording"; job["captureComplete"] = False; first.store.save(job)
        models = FakeModels(); resumed, sink = self.controller(models)
        resumed.announce_ready(); resumed.retry(job["jobId"])
        result = sink.wait("result")
        self.assertEqual(models.asr_calls, 1)
        self.assertEqual(result["result"], "Already source 1.")

    def test_more_than_queue_capacity_is_lazily_pumped(self):
        first, _ = self.controller(FakeModels()); job = first.store.create()
        for index in range(40):
            path = self.root / job["jobId"] / f"segment-{index:04d}.wav"; make_wav(path, seconds=.1)
            job["segments"].append({"segmentId": index, "audioPath": str(path), "stage": "captured",
                                    "hardCut": False, "overlapWithPrevious": False,
                                    "rawStartFrame": index * 1600, "rawEndFrame": (index + 1) * 1600})
        job["status"] = "interrupted"; job["captureComplete"] = True; first.store.save(job)
        models = FakeModels(); resumed, sink = self.controller(models); resumed.retry(job["jobId"])
        sink.wait("result")
        self.assertEqual(models.asr_calls, 40)

    def test_two_minute_pipeline_bounds_segment_calls_and_merges_known_overlap(self):
        class OverlapModels(FakeModels):
            def transcribe(self, path):
                self.asr_calls += 1
                prefix = "" if self.asr_calls == 1 else "overlap words "
                return f"{prefix}segment {self.asr_calls} overlap words", ""

        make_wav(self.wav, seconds=125)
        models = OverlapModels(); controller, sink = self.controller(models)
        controller.file(str(self.wav))
        result = sink.wait("result", timeout=10)
        job = controller.store.load(result["jobId"])
        self.assertGreaterEqual(models.asr_calls, 6)
        self.assertLessEqual(models.asr_calls, 8)
        self.assertEqual(models.asr_calls, len(job["segments"]))
        for segment in job["segments"]:
            with wave.open(segment["audioPath"], "rb") as audio:
                self.assertLessEqual(audio.getnframes(), 20 * engine.SAMPLE_RATE)
        expected = "segment 1 overlap words" + "".join(
            f" segment {index} overlap words" for index in range(2, models.asr_calls + 1))
        self.assertEqual(result["sourceTranscript"], expected)
        self.assertEqual(result["result"], "S" + expected[1:] + ".")

    def test_cancel_during_asr_never_becomes_failure_or_result(self):
        models = BlockingModels(); controller, sink = self.controller(models)
        controller.file(str(self.wav))
        self.assertTrue(models.started.wait(1))
        controller.cancel(); models.release.set(); time.sleep(.1)
        self.assertTrue(any(event.get("status") == "cancelled" for event in sink.events))
        self.assertFalse(any(event["event"] in {"error", "result"} for event in sink.events))

    def test_concurrent_checkpoint_saves_leave_valid_json(self):
        controller, _ = self.controller(FakeModels()); job = controller.store.create()
        def update(index):
            for value in range(20):
                with controller.store.lock:
                    job[f"writer{index}"] = value; controller.store.save(job)
        threads = [threading.Thread(target=update, args=(index,)) for index in range(4)]
        for thread in threads: thread.start()
        for thread in threads: thread.join()
        persisted = json.loads((self.root / job["jobId"] / "job.json").read_text())
        self.assertEqual([persisted[f"writer{i}"] for i in range(4)], [19] * 4)


    def test_worker_has_no_preview_thread_and_never_emits_partials(self):
        models = FakeModels(); controller, sink = self.controller(models)
        controller.file(str(self.wav)); sink.wait("result")
        self.assertFalse(any(thread.name == "speechi-preview" for thread in threading.enumerate()))
        self.assertFalse(any(event["event"] == "partial" for event in sink.events))

    def segments(self, audio, **overrides):
        cfg = dict(self.cfg); cfg.update(overrides); segmenter = engine.Segmenter(cfg); output = []
        for offset in range(0, len(audio), 1600): output += segmenter.feed(audio[offset:offset + 1600])
        return output + segmenter.finish()

    def test_adaptive_threshold_keeps_quiet_speech_over_low_noise(self):
        rng = np.random.default_rng(7); rate = engine.SAMPLE_RATE
        noise = lambda seconds: rng.normal(0, .0007, int(seconds * rate)).astype(np.float32)
        quiet_speech = (np.sin(np.arange(int(1.5 * rate)) / 8) * .009).astype(np.float32)  # RMS ~0.0064 < old 0.012
        output = self.segments(np.concatenate([noise(1), quiet_speech + noise(1.5), noise(2)]))
        self.assertEqual(len(output), 1)
        self.assertGreaterEqual(len(output[0][0]), int(1.5 * rate))
        segmenter = engine.Segmenter(self.cfg); segmenter.feed(noise(1))
        self.assertLess(segmenter.threshold, .0064)  # the old fixed 0.012 would drop this speech
        silent = self.segments(noise(3))
        self.assertEqual(silent, [])

    def test_threshold_never_exceeds_configured_cap_in_loud_rooms(self):
        segmenter = engine.Segmenter(self.cfg)
        segmenter.feed(np.full(engine.SAMPLE_RATE, .2, np.float32))
        self.assertEqual(segmenter.threshold, self.cfg["rms_threshold"])

    def test_pause_longer_than_silence_closes_segment_and_tail_is_trimmed(self):
        rate = engine.SAMPLE_RATE; speech = np.full(rate, .1, np.float32)
        gap = lambda seconds: np.zeros(int(seconds * rate), np.float32)
        short = self.segments(np.concatenate([gap(.5), speech, gap(.6), speech, gap(2)]))
        self.assertEqual(len(short), 1)
        long = self.segments(np.concatenate([gap(.5), speech, gap(1.4), speech, gap(2)]))
        self.assertEqual(len(long), 2)
        audio, _, _, start, end = short[0]
        self.assertEqual(end - start, len(audio))
        trailing = len(audio) - int((.5 + 1 + .6 + 1) * rate)
        self.assertLessEqual(abs(trailing - int(.4 * rate)), 1600)

    def test_short_pause_cuts_only_long_speech_and_only_when_it_is_on(self):
        rate = engine.SAMPLE_RATE; on = {"silence_seconds": .7, "soft_silence_seconds": .4, "soft_after_seconds": 3.0}
        def cuts(speech, pause, **overrides):
            cfg = dict(self.cfg); cfg.update(overrides); segmenter = engine.Segmenter(cfg); output = []
            audio = np.concatenate([np.full(int(speech * rate), .1, np.float32), np.zeros(int(pause * rate), np.float32)])
            for offset in range(0, len(audio), 1600):
                output += [(segmenter.last_cut_kind, item[1]) for item in segmenter.feed(audio[offset:offset + 1600])]
            return output
        self.assertEqual(cuts(3, .5, **on), [("short", False)])
        self.assertEqual(cuts(1, .5, **on), [])
        self.assertEqual(cuts(1, .8, **on), [("silence", False)])
        self.assertEqual(cuts(20, 0, **on), [("hard20", True)])
        self.assertEqual(cuts(3, 1.1), [])  # dictation waits for its full pause
        self.assertEqual(cuts(3, 1.3), [("silence", False)])
        self.assertEqual(cuts(20, 0), [("hard20", True)])

    def test_soft_onset_before_a_silence_cut_opens_the_next_segment(self):
        rate, block = engine.SAMPLE_RATE, 320
        tone = lambda seconds, level: np.full(round(seconds * rate), level, np.float32)
        for wait in (0, .3):  # speech right at the cut, or after more silence
            with self.subTest(wait=wait):
                soft = tone(.1, .008)  # below the threshold of 0.012
                audio = np.concatenate([tone(1, .1), tone(1.1, 0), soft, tone(wait, 0), tone(1, .1), tone(1.2, 0)])
                segmenter = engine.Segmenter(self.cfg); output = []
                for offset in range(0, len(audio), block):
                    cut = segmenter.feed(audio[offset:offset + block])
                    if cut and not output: self.assertEqual(segmenter.pre_size, int(.5 * rate))
                    output += cut
                self.assertEqual(len(output), 2)
                for part, _, _, start, end in output: np.testing.assert_array_equal(part, audio[start:end])
                self.assertEqual(output[1][3], round((2.2 + wait - .5) * rate))
                self.assertEqual(np.count_nonzero(output[1][0] == soft[0]), len(soft))

    def test_noise_floor_ignores_voiced_speech_and_a_starting_microphone(self):
        segmenter = engine.Segmenter(self.cfg); base = self.cfg["rms_threshold"]
        feed = lambda frames, level: [segmenter.feed(np.full(320, level, np.float32)) for _ in range(frames)]
        feed(50, 0); self.assertEqual((len(segmenter.history), segmenter.threshold), (0, base))
        feed(4, .001); self.assertEqual(segmenter.threshold, base)
        feed(1, .001); self.assertAlmostEqual(segmenter.threshold, .003)
        feed(500, .1); self.assertTrue(segmenter.active)
        self.assertAlmostEqual(segmenter.threshold, .003)
        # Steady noise above threshold recovers on a hard 20 s cut instead of latching forever.
        noisy = engine.Segmenter(self.cfg)
        for _ in range(25): noisy.feed(np.full(320, .0005, np.float32))
        self.assertAlmostEqual(noisy.threshold, .002)
        for _ in range(1050): noisy.feed(np.full(320, .005, np.float32))
        self.assertGreater(noisy.threshold, .005)

    def test_capture_live_is_sent_once_on_sound_or_after_450_ms_of_zeros(self):
        def run(levels):
            job = {"jobId": "live", "rawAudioPath": str(self.root / "live.wav")}; sink = Sink()
            controller = SimpleNamespace(cfg=self.cfg, sink=sink, segment_captured=lambda *_: None, capture_completed=lambda _: None)
            session = engine.CaptureSession(controller, job)
            for level in levels: session.blocks.put(np.full(320, level, np.float32))
            session.blocks.put(session.SENTINEL); session._run()
            with wave.open(job["rawAudioPath"], "rb") as raw: self.assertEqual(raw.getnframes(), 320 * len(levels))
            return sink.events
        live = [{"event": "capture_live", "jobId": "live"}]
        self.assertEqual(run([0, 0, 0]), [])
        self.assertEqual(run([0, 0, 0, .001, .1, 0, .1]), live)
        self.assertEqual(run([0] * 22), [])
        self.assertEqual(run([0] * 60), live)

    def test_polish_is_deterministic_and_turkish_aware(self):
        self.assertEqual(engine.polish_text("  istanbul   güzel ,değil mi ? ilk gün", "tr"),
                         "İstanbul güzel,değil mi? İlk gün.")
        self.assertEqual(engine.polish_text("i think so. it works", "en"), "I think so. It works.")
        self.assertEqual(engine.polish_text("Done!", "tr"), "Done!")
        self.assertEqual(engine.polish_text("   ", "tr"), "")


class RecordingsTest(unittest.TestCase):
    """What must never happen: deleting a recording that was made while recordings were kept."""
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.root = Path(self.temp.name) / "jobs"
        self.wav = Path(self.temp.name) / "input.wav"; make_wav(self.wav)

    def tearDown(self):
        self.temp.cleanup()

    def start(self, models=None, **raw):
        sink = Sink()
        return engine.Controller(engine.normalized_config({"jobsPath": str(self.root), **raw}), sink, models or FakeModels(), DummyCapture), sink

    def finish(self, controller, sink, action, event):
        """The folder of the job, after everything that follows its last event."""
        sink.events.clear(); action(); folder = self.root / sink.wait(event)["jobId"]
        deadline = time.time() + 3
        while not any(item["event"] == "queue" and item["pending"] == 0 for item in sink.events[-1:]) and time.time() < deadline: time.sleep(.01)
        return folder

    def test_only_a_job_recorded_with_the_setting_off_is_deleted(self):
        old = self.root / ("a" * 32); old.mkdir(parents=True)
        (old / "raw.wav").write_bytes(b"old"); (old / "job.json").write_text(json.dumps({"jobId": "a" * 32, "status": "completed"}))
        for raw, stays in [({}, True), ({"keepRecordings": True}, True), ({"keepRecordings": None}, True), ({"keepRecordings": False}, False)]:
            with self.subTest(raw=raw):
                controller, sink = self.start(**raw)
                folder = self.finish(controller, sink, lambda: controller.file(str(self.wav)), "result")
                self.assertEqual(folder.exists(), stays)
                self.assertEqual((folder / "raw.wav").exists(), stays)
        self.assertEqual(sorted(path.name for path in old.iterdir()), ["job.json", "raw.wav"])
        self.assertTrue(self.wav.exists())

    def test_failed_job_stays_until_its_retry_succeeds(self):
        controller, sink = self.start(FakeModels(fails=True), keepRecordings=False)
        folder = self.finish(controller, sink, lambda: controller.file(str(self.wav)), "error")
        self.assertTrue((folder / "raw.wav").exists())
        self.finish(controller, sink, lambda: controller.retry(folder.name), "result")
        self.assertFalse(folder.exists())

    def test_job_from_before_the_switch_stays_after_its_retry(self):
        for has_key in (True, False):
            with self.subTest(has_key=has_key):
                controller, sink = self.start(FakeModels(fails=True))
                folder = self.finish(controller, sink, lambda: controller.file(str(self.wav)), "error")
                if not has_key:  # written by a version without the setting
                    job = json.loads((folder / "job.json").read_text()); del job["keepRecording"]; (folder / "job.json").write_text(json.dumps(job))
                controller, sink = self.start(keepRecordings=False)
                self.finish(controller, sink, lambda: controller.retry(folder.name), "result")
                self.assertTrue((folder / "raw.wav").exists())

    def test_nothing_outside_the_own_files_is_deleted(self):
        store = engine.JobStore(self.root); job = store.create(keep=False); job["status"] = "completed"; store.save(job)
        folder = self.root / job["jobId"]; note = folder / "note.txt"; note.write_text("mine")
        job["rawAudioPath"] = str(self.wav)
        store.discard(job)
        self.assertEqual([path.name for path in folder.iterdir()], ["note.txt"])
        elsewhere = Path(self.temp.name) / "elsewhere"; elsewhere.mkdir(); (elsewhere / "raw.wav").write_bytes(b"x")
        (self.root / ("b" * 32)).symlink_to(elsewhere)
        for job_id in ("b" * 32, "../elsewhere", ""): store.discard({"jobId": job_id, "status": "completed", "keepRecording": False})
        self.assertTrue((elsewhere / "raw.wav").exists() and self.wav.exists())

    def write_job(self, number, status, **fields):
        folder = self.root / f"{number:032x}"; folder.mkdir(parents=True); (folder / "raw.wav").write_bytes(b"x")
        (folder / "job.json").write_text(json.dumps({"jobId": folder.name, "status": status, "createdAt": time.time(), **fields}, indent=2)); return folder

    def test_what_failed_goes_at_the_next_start_or_after_a_day_and_only_when_it_says_so(self):
        now, day = time.time(), engine.UNKEPT_SECONDS
        states = ["failed", "cancelled", "completed", "interrupted", "recording", "processing"]
        for is_app_start in (True, False):
            with self.subTest(is_app_start=is_app_start), tempfile.TemporaryDirectory() as folder:
                self.root = Path(folder) / "jobs"; numbers = iter(range(100))
                fresh = [self.write_job(next(numbers), status, keepRecording=False) for status in states]
                old = [self.write_job(next(numbers), status, keepRecording=False, createdAt=now - day - 5) for status in states]
                kept = [self.write_job(next(numbers), status, createdAt=now - 9 * day, **keep) for status in states
                        for keep in ({}, {"keepRecording": True}, {"keepRecording": None}, {"keepRecording": 0}, {"sourceTranscript": '"keepRecording": false'})]
                kept.append(self.write_job(next(numbers), "failed", keepRecording=False, jobId="f" * 32))  # not its own job.json
                broken = self.write_job(next(numbers), "failed"); (broken / "job.json").write_text('{"keepRecording": false, "jobId'); kept.append(broken)
                controller, _ = self.start()  # whatever the setting says now
                controller.is_app_start = is_app_start; offered = {job["jobId"] for job in controller.leftovers()}
                self.assertTrue(all((self.root / job_id / "raw.wav").exists() for job_id in offered)); self.assertEqual(fresh[0].name in offered, not is_app_start)
                self.assertEqual([path.exists() for path in old], [False] * len(old))
                self.assertEqual([path.exists() for path in fresh], [not is_app_start] * len(fresh))
                self.assertTrue(all((path / "raw.wav").exists() and (path / "job.json").exists() for path in kept))

    def test_failed_job_can_be_retried_for_a_day_also_with_a_new_engine(self):
        def fail(**raw):
            controller, sink = self.start(FakeModels(fails=True), **raw)
            return controller, self.finish(controller, sink, lambda: controller.file(str(self.wav)), "error")
        _, folder = fail(keepRecordings=False)
        controller, sink = self.start(keepRecordings=False)  # after a crash of the engine
        self.assertEqual([job["jobId"] for job in controller.leftovers()], [folder.name])
        self.finish(controller, sink, lambda: controller.retry(folder.name), "result"); self.assertFalse(folder.exists())
        later = time.time() + engine.UNKEPT_SECONDS + 5
        for raw, stays in [({"keepRecordings": False}, False), ({"keepRecordings": True}, True), ({}, True)]:
            with self.subTest(raw=raw):
                controller, folder = fail(**raw); controller.clean_up(); self.assertTrue(folder.exists())
                with mock.patch.object(engine.time, "time", lambda: later):
                    controller.active_job_id = folder.name; controller.clean_up(); self.assertTrue(folder.exists())  # its Retry is running
                    controller.active_job_id = None; controller.clean_up()
                self.assertEqual(folder.exists(), stays)

    def test_log_has_texts_only_with_the_setting_on(self):
        class Secret(FakeModels):
            def transcribe(self, path):
                if self.fails: self.fails = False; raise RuntimeError("cannot read gizli metin")
                return "gizli metin", "tr"
        for keep in (False, True):
            with self.subTest(keep=keep):
                log = Path(self.temp.name) / f"{keep}.log"; stream = io.StringIO(); real = engine.EventSink(stream, log, logs_texts=keep)
                controller, sink = self.start(Secret(fails=True), keepRecordings=keep); send = sink.send
                sink.send = lambda event: (send(event), real.send(event))
                folder = self.finish(controller, sink, lambda: controller.file(str(self.wav)), "error")
                self.finish(controller, sink, lambda: controller.retry(folder.name), "result"); controller.command_state("on", "user")
                logged = log.read_text(encoding="utf-8")
                self.assertIn("gizli metin", stream.getvalue())
                if keep: self.assertEqual(logged, stream.getvalue())
                else: self.assertNotIn("gizli", logged)
                for start in ('{"event":"result"', '{"event":"error"', '{"event":"status","status":"processing"', '{"event":"command_state","state":"on"'):
                    self.assertIn("\n" + start, "\n" + logged)

    def test_what_is_told_of_an_error_is_not_its_message(self):
        try: raise ValueError("gizli metin")
        except ValueError as error: self.assertRegex(engine.error_name(error), r"^ValueError at test_speechi_engine\.py:\d+$")


class SpeechModelsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.root = Path(self.temp.name)
        self.cfg = engine.normalized_config({})

    def tearDown(self):
        self.temp.cleanup()

    def wav(self, seconds, amplitude=.1):
        path = self.root / f"clip-{seconds}-{amplitude}.wav"; make_wav(path, seconds, amplitude); return str(path)

    def test_whisper_output_without_words_is_empty(self):
        models = engine.SpeechModels(self.cfg, whisper=FakeWhisper("."))
        self.assertEqual(models.transcribe(self.wav(1.5)), ("", "tr"))

    def test_whisper_recognizer_uses_pinned_ggml_files_threads_and_language(self):
        revision = "5359861c739e955e79d9a303bcbc70fb988958b1"
        cases = [
            ({"asrLanguage": "Turkish"}, b"tr", "ggml-large-v3-turbo-q8_0.bin"),
            ({"asrLanguage": "auto"}, b"", "ggml-large-v3-turbo-q8_0.bin"),
            ({"asrModel": "csukuangfj/sherpa-onnx-whisper-small"}, b"tr", "ggml-small-q8_0.bin"),
            ({"asrModel": "csukuangfj/sherpa-onnx-whisper-tiny"}, b"tr", "ggml-tiny-q8_0.bin"),
        ]
        for raw, language, filename in cases:
            with self.subTest(raw=raw):
                native = FakeNative()
                cfg = engine.normalized_config(raw)
                asr = engine.WhisperASR(cfg, native=native, model_dir="/models/m")
                self.assertEqual(asr.decode(np.zeros(1600, np.float32)), "merhaba")
                self.assertEqual(asr.decode(np.zeros(800, np.float64)), "merhaba")
                self.assertEqual(native.loads, [(f"/models/m/{filename}".encode(), 1)])
                self.assertEqual(native.calls, [(1234, 1600, language, 4), (1234, 800, language, 4)])
                self.assertEqual(engine.WHISPER_MODELS[cfg["asr_model"]][1], revision)
                self.assertEqual(engine.whisper_files(cfg["asr_model"]), (filename,))

    def test_close_frees_the_native_context_once(self):
        native = FakeNative(); asr = engine.WhisperASR(engine.normalized_config({}), native=native, model_dir="/m")
        asr.close(); self.assertEqual(native.freed, [])
        asr.decode(np.zeros(16, np.float32)); asr.close(); asr.close()
        self.assertEqual(native.freed, [1234])

    def test_whisper_load_and_transcribe_failures_raise(self):
        cfg = engine.normalized_config({})
        with self.assertRaises(RuntimeError):
            engine.WhisperASR(cfg, native=FakeNative(load_ok=False), model_dir="/m").decode(np.zeros(16, np.float32))
        with self.assertRaises(RuntimeError):
            engine.WhisperASR(cfg, native=FakeNative(text=None), model_dir="/m").decode(np.zeros(16, np.float32))

    def test_preload_loads_selected_whisper_once_and_never_raises(self):
        native = FakeNative(); asr = engine.WhisperASR(self.cfg, native=native, model_dir="/m")
        models = engine.SpeechModels(self.cfg, whisper=asr)
        models.preload(); asr.decode(np.zeros(16, np.float32))
        self.assertEqual(len(native.loads), 1)
        broken = engine.SpeechModels(self.cfg, whisper=engine.WhisperASR(self.cfg, native=FakeNative(load_ok=False), model_dir="/m"))
        broken.preload()


class DeleteModelTest(unittest.TestCase):
    """What must never happen: deleting something in the shared Hugging Face cache that is not Speechi's, or the model in use."""
    def setUp(self):
        from huggingface_hub import constants
        temp = tempfile.TemporaryDirectory(); self.addCleanup(temp.cleanup); self.cache = Path(temp.name)
        patch = mock.patch.object(constants, "HF_HUB_CACHE", str(self.cache)); patch.start(); self.addCleanup(patch.stop)
        self.downloads = {download[2]: download for _, _, download in engine.model_downloads()}

    def put(self, name, size=None, revision=None, link=None):
        """A model as a download leaves it; the files are as large as the real ones, but empty on the disk."""
        repo, pinned, _, full, sha256 = self.downloads[name]
        path = engine.cached_file(repo, revision or pinned, link or name); blob = engine.cached_file(repo, pinned, "").parents[1] / "blobs" / sha256
        for item in (path, blob): item.parent.mkdir(parents=True, exist_ok=True)
        if size is not None: blob = blob.with_name(f"{sha256}.speechi-partial")
        if not blob.exists():
            with blob.open("wb") as handle: handle.truncate(size or full)
        if size is None: path.symlink_to(os.path.relpath(blob, path.parent))
        return {path, blob} if size is None else {blob}

    def files(self): return {path for path in self.cache.rglob("*") if path.is_symlink() or path.is_file()}

    def test_only_the_own_files_of_a_model_not_in_use_are_deleted(self):
        turbo, large, small, tiny = (engine.WHISPER_MODELS[model][0] for model in
                                     (engine.WHISPER_TURBO, engine.WHISPER_LARGE_V3, engine.WHISPER_SMALL, engine.WHISPER_TINY))
        english, french = "models/en-ru-uk.tzf.gz", "models/fr-de.tzf.gz"
        own = {name: self.put(name) for name in (turbo, large, english)}; own[french] = self.put(french, size=1000)
        # Of others: the same file at another revision, a file in the shared store, other files of the same repository, other repositories.
        self.put(small); self.put(small, revision="main-of-somebody", link="renamed.bin")
        link, blob = sorted(self.put(tiny), key=lambda path: not path.is_symlink())
        store = self.cache / "blobs" / "c2" / blob.name; store.parent.mkdir(parents=True); blob.rename(store); blob.symlink_to(store)
        whisper = blob.parents[1]
        for path in (blob.with_name("a" * 64), blob.with_name("b" * 64 + ".incomplete"), whisper / "trees" / "x.json", whisper / "refs" / "main",
                     self.cache / "models--other--model" / "blobs" / blob.name, self.cache / "ggml-large-v3.bin"):
            path.parent.mkdir(parents=True, exist_ok=True); path.write_bytes(b"not ours")
        everything = self.files()

        cfg = engine.normalized_config({"asrModel": engine.WHISPER_TURBO})
        listed = {model["file"]: model for model in engine.downloaded_models(cfg)}
        self.assertEqual({name: (model["size"], model["complete"], model["inUse"]) for name, model in listed.items()}, {
            turbo: (874188075, True, True), large: (3095033483, True, False), english: (33400935, True, False), french: (1000, False, False)})
        self.assertEqual(listed[english]["languages"], ["en", "ru"])
        for name in (turbo, small, tiny, None, "", 5, "../../ggml-large-v3.bin", str(self.cache / "ggml-large-v3.bin"), "models--other--model"):
            engine.delete_model(cfg, name); self.assertEqual(self.files(), everything, name)
        for name in (large, english, french):
            engine.delete_model(cfg, name); everything -= own[name]; self.assertEqual(self.files(), everything, name)
        self.assertEqual([model["file"] for model in engine.downloaded_models(cfg)], [turbo])

        # In use is what the settings say now: the Turkish TinyASR needs no download, the English one does.
        files = self.put(english)
        with mock.patch.object(engine, "TINYASR_LIB", self.cache / "ggml-large-v3.bin"):  # any file that is there
            for language, left in (("ru", files), ("tr", set())):
                engine.delete_model(engine.normalized_config({"asrModel": engine.TINYASR, "asrLanguage": language}), english)
                self.assertEqual(files & self.files(), left)


class FakeClock:
    def __init__(self): self.now = 1000.0
    def __call__(self): return self.now


class CommandModeTest(unittest.TestCase):
    """Voice command mode with a fake microphone, a fake Whisper and a hand-moved clock."""
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name); self.clock = FakeClock(); self.sink = Sink(); self.sources = []

    def start(self, whisper=None, **raw):
        test = self
        class Source:
            def __init__(self, on_block): self.on_block = on_block; test.sources.append(self)
            def start(self): pass
            def stop(self): test.sink.send({"event": "source_closed"})
        self.whisper = whisper or FakeWhisper("chrome aç")
        cfg = engine.normalized_config({"jobsPath": str(self.root / "jobs"), **raw})
        self.models = engine.SpeechModels(cfg, whisper=self.whisper)
        self.controller = engine.Controller(
            cfg, self.sink, self.models, DummyCapture,
            lambda controller: engine.CommandSession(controller, source_factory=Source, clock=self.clock))
        self.controller.handle({"cmd": "command_start"})
        self.addCleanup(lambda: self.controller.command and self.controller.command.end("user"))
        return self.controller.command

    def until(self, condition):
        deadline = time.time() + 3
        while not condition():
            if time.time() > deadline: raise AssertionError(f"timed out: {self.sink.events!r}")
            time.sleep(.001)

    def feed(self, seconds, amplitude, block=.1):
        """Deliver blocks in step with the clock; each block is consumed before the next one."""
        session = self.controller.command
        for _ in range(round(seconds / block)):
            self.clock.now += block
            self.sources[-1].on_block(np.full(int(block * engine.SAMPLE_RATE), amplitude, np.float32))
            self.until(lambda: session.blocks.empty() or session.ended)

    def of(self, *names): return [event for event in list(self.sink.events) if event["event"] in names]
    def finals(self): return [event for event in self.of("command_final") if event["text"]]
    def state(self): return [(event["state"], event["reason"]) for event in self.of("command_state")]

    def assert_closed_before_off(self, reason):
        self.until(lambda: self.state()[-1:] == [("off", reason)])
        self.assertEqual([event["event"] for event in self.sink.events][-2:], ["source_closed", "command_state"])
        self.assertIsNone(self.controller.command)

    def test_each_utterance_gets_partials_then_one_final_and_nothing_follows_off(self):
        self.start()
        for number in (1, 2):
            self.feed(1, .1); self.until(lambda: self.of("command_partial")[-1:] and
                                         self.of("command_partial")[-1]["utteranceId"] == number)
            self.feed(1, 0); self.until(lambda: len(self.finals()) == number)
        events = [(event["event"], event["utteranceId"]) for event in self.of("command_partial", "command_final")]
        self.assertEqual(events, sorted(events, key=lambda item: (item[1], item[0] == "command_final")))
        self.assertEqual([event["utteranceId"] for event in self.of("command_final")], [1, 2])

        gate, started = threading.Event(), threading.Event()
        def slow_decode(audio): started.set(); gate.wait(2); return "late"
        self.whisper.decode = slow_decode
        self.feed(.5, .1); self.assertTrue(started.wait(1))  # a partial is being decoded while its utterance closes
        self.feed(1, 0); started.clear(); gate.set(); self.until(lambda: len(self.finals()) == 3)
        self.assertFalse([event for event in self.of("command_partial") if event["text"] == "late"])
        gate.clear(); self.feed(.5, .1); self.assertTrue(started.wait(1))
        self.controller.handle({"cmd": "command_stop"}); gate.set(); time.sleep(.05)
        self.assert_closed_before_off("user")

    def test_speech_that_starts_just_before_the_idle_limit_is_not_cut_off(self):
        self.start(); self.feed(118, 0, block=1)
        self.feed(1, .1); self.until(lambda: self.of("command_partial"))
        self.feed(3, .1); self.feed(1, 0); self.until(lambda: self.finals())
        self.assertEqual(self.state(), [("on", "user")])

    def test_silence_is_never_decoded(self):
        self.start(); self.feed(5, 0)
        self.assertEqual(self.whisper.calls, 0)

    def test_continuous_noise_gives_no_text_and_still_goes_idle(self):
        self.start()
        self.feed(141, .1, block=1); self.assert_closed_before_off("idle")  # waits for the next 20 s cut
        self.assertTrue(self.of("command_final")); self.assertEqual(self.finals(), [])

    def test_hallucination_and_symbol_only_text_is_discarded(self):
        for text in ("Altyazı M.K.", "altyazı mk", "...", " ♪ "): self.assertEqual(engine.command_text(text), "")
        self.assertEqual(engine.command_text("Altyazı M.K. aç"), "Altyazı M.K. aç")

    def test_ends_itself_and_closes_the_stream_before_off(self):
        self.start(); self.feed(.2, 0); self.clock.now += 3; self.assert_closed_before_off("audio_stalled")
        self.start()
        with mock.patch.object(engine.os, "getppid", return_value=-1): self.assert_closed_before_off("parent_gone")
        with mock.patch.object(engine.sys, "stderr", io.StringIO()):
            self.start(SimpleNamespace(decode=mock.Mock(side_effect=RuntimeError("boom"))))
            self.feed(.5, .1); self.assert_closed_before_off("decode_failed")
            with mock.patch.object(engine.CommandSession, "start", side_effect=OSError("no device")): self.start()
            self.assert_closed_before_off("mic_failed")
        self.assertFalse(self.of("error"))

    def test_active_dictation_drops_command_audio_and_gets_the_same_result(self):
        wav = self.root / "input.wav"; make_wav(wav)
        gate, transcribed = threading.Event(), threading.Event()
        class Whisper(FakeWhisper):
            job_calls = 0
            def decode(self, audio):
                if threading.current_thread().name != "speechi-inference": return super().decode(audio)
                transcribed.set(); gate.wait(2); self.job_calls += 1
                return "dikte metni"
        self.start(Whisper("chrome aç"))
        self.feed(.5, .1); self.until(lambda: self.of("command_partial"))
        calls = self.whisper.calls
        self.controller.handle({"cmd": "file", "path": str(wav)}); self.assertTrue(transcribed.wait(1))
        self.feed(130, .1, block=1); self.assertEqual(self.whisper.calls, calls)  # longer than the idle limit
        self.assertEqual([event["text"] for event in self.of("command_final")], [""])  # the shown partial is cleared
        gate.set(); result = self.sink.wait("result")
        self.assertEqual((result["result"], self.whisper.job_calls), ("Dikte metni.", 1))
        self.feed(1, .1); self.feed(1, 0); self.until(self.finals)  # still listening

        self.controller.handle({"cmd": "command_stop"}); self.sink.events.clear()
        self.controller.handle({"cmd": "file", "path": str(wav)}); alone = self.sink.wait("result")
        drop = lambda event: {key: value for key, value in event.items() if key != "jobId"}
        self.assertEqual(drop(result), drop(alone))

    def test_log_file_never_contains_command_text(self):
        log = self.root / "engine.log"; plain = self.sink
        real = engine.EventSink(io.StringIO(), log)
        send = plain.send
        plain.send = lambda event: (send(event), real.send(event))
        self.start(FakeWhisper("gizli metin"))
        self.feed(1, .1); self.until(lambda: self.of("command_partial")); self.feed(1, 0); self.until(self.finals)
        self.controller.handle({"cmd": "command_stop"})
        self.assertIn("gizli metin", real.stream.getvalue())
        logged = log.read_text(encoding="utf-8")
        self.assertIn("command_state", logged); self.assertNotIn("gizli", logged); self.assertNotIn("command_final", logged)
        self.assertEqual(list((self.root / "jobs").iterdir()), [])

    def test_start_and_stop_twice_only_repeat_the_state(self):
        self.start(); self.controller.handle({"cmd": "command_start"})
        self.controller.handle({"cmd": "command_stop"}); self.controller.handle({"cmd": "command_stop"})
        self.assertEqual(self.state(), [("on", "user")] * 2 + [("off", "user")] * 2)
        self.assertEqual((len(self.sources), len(self.of("source_closed")), len(self.of("error"))), (1, 1, 0))


if __name__ == "__main__":
    unittest.main()
