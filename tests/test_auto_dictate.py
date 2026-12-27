"""Playback tests with simulated inference and a PipeWire volume backend."""

import copy
import importlib.util
import json
import math
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import ModuleType
from unittest.mock import Mock, patch

import numpy as np

SCRIPT = Path(__file__).resolve().parents[1] / "modules/home/ai/auto-dictate.py"
spec = importlib.util.spec_from_file_location("auto_dictate", SCRIPT)
dictate = importlib.util.module_from_spec(spec)
models = {
    name: ModuleType(name)
    for name in ("langid", "langid.langid", "onnxruntime", "sherpa_onnx")
}
with (
    patch.dict(sys.modules, models),
    patch.object(sys, "argv", [str(SCRIPT)] + [""] * 9),
):
    spec.loader.exec_module(dictate)


class PlaybackTests(unittest.TestCase):
    def setUp(self):
        self.settings = dictate.SWITCHES.copy()
        for name, value in (
            ("settings", self.settings),
            ("sink_cache", (float("-inf"), None)),
            ("recording", False),
            ("speaking", False),
            ("commit_at", None),
            ("commits_queued", 0),
            ("segments", dictate.queue.Queue()),
            ("state", "listening"),
            ("notify", Mock()),
            ("notify_segment", Mock()),
        ):
            context = patch.object(dictate, name, value)
            context.start()
            self.addCleanup(context.stop)
        with patch.object(threading.Thread, "start"):
            self.speaker = dictate.Speaker(".", dictate.OthersDucking())
            self.probe = dictate.VoiceProbe(self.speaker, self.speaker.others)
        self.player = self.speaker.player = Mock()
        self.speaker.player_name = "test-stream"
        clock = patch.object(dictate.time, "monotonic", side_effect=lambda: self.now)
        clock.start()
        self.addCleanup(clock.stop)
        self.speaker.started = 0
        self.speaker.played = [("This is a reply.", "reply-1", 5)]
        self.now = 2
        self.frame = np.full(dictate.FRAME, 2000, dtype="int16")
        self.listener = dictate.Listener.__new__(dictate.Listener)
        self.listener.lock = threading.Lock()
        self.listener.profile = np.array([1.0])
        self.listener.voice = Mock(return_value=np.array([0.8]))
        self.listener.c50 = Mock(return_value=20)
        self.probe.attach(self.listener)

    def speak(self, frames):
        self.probe.start([self.frame])
        for _ in range(frames - 1):
            self.probe.push(self.frame, True)

    def test_vad_ducks_playback_and_segment_end_restores_it(self):
        voice = dictate.Voice.__new__(dictate.Voice)
        voice.speaker = self.speaker
        vad = Mock(side_effect=lambda frame: float(frame.any()))
        segmenter = dictate.Segmenter(vad, Mock(return_value=1), self.probe)
        silence = self.frame * 0
        with patch.object(dictate, "voice", voice):
            segmenter.feed(silence)
            segmenter.feed(self.frame)
            self.assertEqual(
                self.speaker.ducking.target, self.speaker.current_playback()
            )
            for _ in range(dictate.frames(0.8)):
                segmenter.feed(self.frame)
            for _ in range(dictate.TURN_CHECK):
                segmenter.feed(silence)
        self.player.kill.assert_not_called()
        self.assertIsNone(self.speaker.ducking.target)
        self.assertIsInstance(dictate.segments.get_nowait(), dictate.Segment)
        for _ in range(dictate.COMMIT_SILENCE):
            segmenter.feed(silence)
        self.assertIs(dictate.segments.get_nowait(), dictate.COMMIT)

    def test_match_holds_playback_before_notification_returns(self):
        entered, release = threading.Event(), threading.Event()

        def blocked_notification(*args, **kwargs):
            entered.set()
            release.wait(2)

        dictate.notify_segment.side_effect = blocked_notification
        self.speak(dictate.LIVE_CHECK_SPEECH)
        self.probe.check_once()
        try:
            self.assertTrue(entered.wait(1))
            self.player.kill.assert_called_once()
            self.assertIsNone(self.speaker.ducking.target)
            dictate.notify_segment.assert_called_once_with(
                "Voice matched your profile", silent=True
            )
            _, held = self.probe.stop()
            self.assertIsNotNone(held)
            self.assertTrue(self.probe.matched_now())
            self.assertTrue(self.speaker.resume(held))
            self.assertEqual(
                self.speaker.queue.get_nowait()[1:], ("This is a reply.", "reply-1")
            )
        finally:
            release.set()

    def test_other_voice_and_c50_only_keep_playback(self):
        self.listener.voice.return_value = np.array([0.1])
        self.speak(dictate.LIVE_DECIDE_SPEECH)
        self.probe.check_once()
        self.assertIsNone(self.speaker.ducking.target)
        self.listener.c50.assert_not_called()
        for disable_profile in (False, True):
            with self.subTest(disable_profile=disable_profile):
                self.listener.profile = np.array([1.0]) if disable_profile else None
                self.settings["voiceProfile"] = not disable_profile
                self.speak(dictate.LIVE_ECHO_SPEECH)
                self.assertIsNone(self.speaker.ducking.target)
                self.probe.check_once()
                generation, held = self.probe.stop()
                self.assertIsNone(held)
                similar = 0.8 if disable_profile else None
                self.assertIsNone(self.probe.confirm(generation, similar, 20))
        self.player.kill.assert_not_called()
        dictate.notify_segment.assert_not_called()

    def test_speech_onset_lowers_other_apps_whatever_the_check_decides(self):
        others = self.speaker.others
        for voice, profile in ((0.1, True), (0.8, True), (0.8, False)):
            with self.subTest(voice=voice, profile=profile):
                self.listener.voice.return_value = np.array([voice])
                self.listener.profile = np.array([1.0]) if profile else None
                others.until = 0
                self.probe.start([self.frame])
                self.assertIn("speech", others.reasons)  # before any check
                for _ in range(dictate.LIVE_DECIDE_SPEECH - 1):
                    self.probe.push(self.frame, True)
                with patch.object(threading.Thread, "start"):
                    while self.probe.check_once():
                        pass
                self.assertIn("speech", others.reasons)
                self.probe.stop()
                self.assertNotIn("speech", others.reasons)
                self.assertEqual(others.until, self.now + dictate.OTHERS_SPEECH_HOLD)

    def test_dictation_without_voice_mode_lowers_other_apps(self):
        with patch.object(threading.Thread, "start"):
            others = dictate.OthersDucking()
            probe = dictate.VoiceProbe(None, others)
        probe.attach(self.listener)
        probe.start([self.frame])
        self.assertIn("speech", others.reasons)
        probe.stop()
        self.assertNotIn("speech", others.reasons)
        self.assertGreater(others.until, self.now)

    def test_segment_too_short_to_send_still_restores_other_apps(self):
        others = self.speaker.others
        vad = Mock(side_effect=lambda frame: float(frame.any()))
        segmenter = dictate.Segmenter(vad, Mock(return_value=1), self.probe)
        silence = self.frame * 0
        segmenter.feed(silence)
        segmenter.feed(self.frame)  # a click: onset, then nothing
        self.assertIn("speech", others.reasons)
        while not segmenter.idle:
            segmenter.feed(silence)
        self.assertTrue(dictate.segments.empty())
        self.assertNotIn("speech", others.reasons)
        self.assertEqual(others.until, self.now + dictate.OTHERS_SPEECH_HOLD)

    def test_probe_error_clears_ducking(self):
        self.listener.voice.side_effect = RuntimeError("inference error")
        self.speak(dictate.LIVE_CHECK_SPEECH)
        self.probe.check_once()
        self.assertIsNone(self.speaker.ducking.target)
        self.player.kill.assert_not_called()

    def test_live_match_after_segment_end_is_stale(self):
        def finish_segment(audio):
            self.probe.stop()
            return np.array([0.8])

        self.listener.voice.side_effect = finish_segment
        self.speak(dictate.LIVE_CHECK_SPEECH)
        self.probe.check_once()
        self.player.kill.assert_not_called()
        dictate.notify_segment.assert_not_called()

    def test_live_match_after_disable_is_ignored(self):
        def disable_profile(audio):
            self.settings["voiceProfile"] = False
            return np.array([0.8])

        self.listener.voice.side_effect = disable_profile
        self.speak(dictate.LIVE_CHECK_SPEECH)
        self.probe.check_once()
        self.player.kill.assert_not_called()
        dictate.notify_segment.assert_not_called()

    def test_new_reply_on_same_pipe_rejects_live_and_completed_matches(self):
        self.speaker.played.append(("Here is another reply.", "reply-2", 5))

        def next_reply(audio):
            self.now = 6
            return np.array([0.8])

        self.listener.voice.side_effect = next_reply
        self.speak(dictate.LIVE_CHECK_SPEECH)
        with patch.object(threading.Thread, "start"):
            self.probe.check_once()
        generation, held = self.probe.stop()
        self.assertIsNone(held)
        self.assertIsNone(self.probe.confirm(generation, 0.8, 20))
        self.player.kill.assert_not_called()

    def test_completed_match_only_for_latest_segment_and_current_reply(self):
        self.speak(dictate.MIN_JOINED_SPEECH)
        previous, _ = self.probe.stop()
        self.speak(dictate.MIN_JOINED_SPEECH)
        generation, _ = self.probe.stop()
        self.assertIsNone(self.probe.confirm(previous, 0.8, 20))
        self.assertIsNone(self.probe.confirm(generation, 0.8, 2))
        self.player.kill.assert_not_called()
        transcribe = Mock()

        def result():
            self.player.kill.assert_called_once()
            return "Keep working.", [], None

        transcribe.receive.side_effect = result
        listener = Mock(return_value=(0.8, 20))
        listener.similar.return_value = 0.8
        with patch.object(dictate, "other_recorder", return_value=None):
            text, *_ = dictate.judge(
                self.frame,
                "turn",
                transcribe,
                listener,
                Mock(),
                {"keep", "working"},
                Mock(),
                on_voice=lambda similar, c50: self.probe.confirm(
                    generation, similar, c50
                ),
            )
        self.assertEqual(text, "Keep working.")

    def run_worker(self, *events, judge=None, listener=None):
        """Run the segment worker over the events, with the given judge()."""
        voice = dictate.Voice.__new__(dictate.Voice)
        voice.speaker = self.speaker
        listener = listener or Mock(return_value=(0.8, 20))
        listener.profile = self.listener.profile
        segments = Mock()
        segments.get.side_effect = [*events, StopIteration]
        words = Path(self.id()).with_suffix(".words")
        self.addCleanup(words.unlink, missing_ok=True)
        words.write_text("")
        with (
            patch.object(dictate, "voice", voice),
            patch.object(dictate, "segments", segments),
            patch.object(dictate, "Parakeet", Mock()),
            patch.object(dictate, "Listener", Mock(return_value=listener)),
            patch.object(dictate, "langid", Mock()),
            patch.object(dictate, "keep_segment", Mock()),
            patch.object(dictate.args, "words", str(words)),
            patch.object(dictate.args, "keypresses", None),
            patch.object(dictate, "judge", side_effect=judge),
            self.assertRaises(StopIteration),
        ):
            dictate.worker(self.probe)
        return listener

    def segment(self, audio, start, generation=None):
        end = start + len(audio) // dictate.FRAME
        return dictate.Segment(
            audio, start, end, False, False, "turn", [], generation, None, False
        )

    def test_transcription_error_after_completed_match_resumes_reply(self):
        self.speak(dictate.MIN_JOINED_SPEECH)
        generation, _ = self.probe.stop()

        def judge(audio, *args, on_voice=None, **kwargs):
            on_voice(0.8, 20)
            self.player.kill.assert_called_once()
            raise ValueError("malformed reply")

        self.run_worker(self.segment(self.frame, 0, generation), judge=judge)
        self.assertEqual(
            self.speaker.queue.get_nowait()[1:], ("This is a reply.", "reply-1")
        )

    def test_matched_speech_that_is_not_sent_resumes_reply(self):
        words = [{"text": "Chasch"}, {"text": "mer"}, {"text": "hälfe"}]
        for case, verdict in (
            ("not English", (None, words, False)),
            ("unfinished, held", ("", words, True)),
            ("unsure", ("", words, False)),
        ):
            with self.subTest(case):
                self.player.kill.reset_mock()
                self.speaker.player = self.player
                self.speaker.player_name = "test-stream"
                self.speaker.started = 0
                self.speaker.played = [("This is a reply.", "reply-1", 5)]
                self.probe.attach(self.listener)
                self.speaker.queue = dictate.queue.Queue()
                self.speak(dictate.LIVE_CHECK_SPEECH)
                self.probe.check_once()
                self.player.kill.assert_called_once()
                generation, barged = self.probe.stop()
                event = self.segment(self.frame, 0, generation)
                self.run_worker(
                    event._replace(barged=barged), judge=lambda *a, **k: verdict
                )
                self.assertEqual(
                    self.speaker.queue.get_nowait()[1:],
                    ("This is a reply.", "reply-1"),
                )
                self.assertIsNone(self.speaker.held)

    def test_onset_after_held_lone_word_can_hold_reply(self):
        onset = np.concatenate([self.frame] * 2)
        verdicts = iter([("", [{"text": "so"}], True), ("", [], False)])

        def judge(audio, *args, on_voice=None, **kwargs):
            on_voice(0.1, 20)  # the lone word drags the joined score down
            return next(verdicts)

        self.speak(dictate.MIN_JOINED_SPEECH)
        generation, _ = self.probe.stop()
        lone = self.segment(self.frame, 0)
        listener = self.run_worker(
            lone, self.segment(onset, 2, generation), judge=judge
        )
        self.player.kill.assert_called_once()
        np.testing.assert_array_equal(listener.call_args.args[0], onset)

    def test_failed_onset_check_keeps_the_transcription(self):
        judged = []

        def judge(audio, *args, on_voice=None, **kwargs):
            on_voice(0.1, 20)
            judged.append(audio)
            return (
                ("", [{"text": "so"}], True)
                if len(judged) == 1
                else (
                    "",
                    [],
                    False,
                )
            )

        self.speak(dictate.MIN_JOINED_SPEECH)
        generation, _ = self.probe.stop()
        listener = Mock(side_effect=RuntimeError("inference error"))
        listener.profile = self.listener.profile
        self.run_worker(
            self.segment(self.frame, 0),
            self.segment(self.frame, 2, generation),
            judge=judge,
            listener=listener,
        )
        self.assertEqual(len(judged), 2)
        self.player.kill.assert_not_called()

    def test_sentences_get_a_pause_between_them_clauses_do_not(self):
        class Done(BaseException):
            pass

        class Queue(dictate.queue.Queue):
            def get_nowait(self):
                if self.empty():
                    raise Done
                return super().get_nowait()

        rate = 1000
        audio = Mock(samples=[0.5] * rate, sample_rate=rate)
        self.speaker.tts = Mock(generate=Mock(return_value=audio))
        self.speaker.load = Mock()
        self.speaker.queue = Queue()
        for part in ("Here is one,", "and its clause.", "Next."):
            self.speaker.queue.put((self.speaker.generation, part, "reply-1"))
        with self.assertRaises(Done):
            self.speaker.run()
        pause = ("", "reply-1", dictate.SENTENCE_PAUSE)
        self.assertEqual(
            self.speaker.played,
            [
                ("This is a reply.", "reply-1", 5),
                pause,
                ("Here is one,", "reply-1", 1.0),
                ("and its clause.", "reply-1", 1.0),
                pause,
                ("Next.", "reply-1", 1.0),
            ],
        )
        written = [len(c.args[0]) for c in self.player.stdin.write.call_args_list]
        silence = 2 * int(dictate.SENTENCE_PAUSE * rate)
        self.assertEqual(written, [silence + 2 * rate, 2 * rate, silence + 2 * rate])

    def test_another_message_gets_a_long_pause_less_the_silence_before(self):
        class Done(BaseException):
            pass

        class Queue(dictate.queue.Queue):
            def get_nowait(self):
                if self.empty():
                    raise Done
                return super().get_nowait()

        audio = Mock(samples=[0.5] * 1000, sample_rate=1000)
        self.speaker.tts = Mock(generate=Mock(return_value=audio))
        self.speaker.load = Mock()
        # The pause goes with reply-1: speech in it cuts reply-1 off, not
        # reply-2, unheard.
        for now, reply, pause in (
            (2, "reply-2", [("", "reply-1", dictate.REPLY_PAUSE)]),  # in reply-1
            (6, "reply-2", [("", "reply-1", dictate.REPLY_PAUSE - 1)]),  # 1 s after
            # Its own next sentence: the second of silence was pause enough.
            (6, "reply-1", []),
        ):
            with self.subTest(now=now, reply=reply):
                self.now = now
                self.speaker.started = 0
                self.speaker.played = [("This is a reply.", "reply-1", 5)]
                self.speaker.queue = Queue()
                self.speaker.queue.put((self.speaker.generation, "Next.", reply))
                with self.assertRaises(Done):
                    self.speaker.run()
                self.assertEqual(self.speaker.played[1:-1], pause)

    def test_speed_and_pause_follow_the_bar_settings(self):
        class Done(BaseException):
            pass

        class Queue(dictate.queue.Queue):
            def get_nowait(self):
                if self.empty():
                    raise Done
                return super().get_nowait()

        rate = 1000
        audio = Mock(samples=[0.5] * rate, sample_rate=rate)
        generate = Mock(return_value=audio)
        self.speaker.tts = Mock(generate=generate)
        self.speaker.load = Mock()
        self.speaker.queue = Queue()
        self.speaker.queue.put((self.speaker.generation, "Here is one.", "reply-1"))
        settings = {**dictate.SWITCHES, "voiceSpeed": 1.3, "sentencePause": 0.2}
        with patch.object(dictate, "settings", settings), self.assertRaises(Done):
            self.speaker.run()
        self.assertEqual(generate.call_args.kwargs["speed"], 1.3)
        self.assertIn(("", "reply-1", 0.2), self.speaker.played)
        written = [len(c.args[0]) for c in self.player.stdin.write.call_args_list]
        self.assertEqual(written, [2 * int(0.2 * rate) + 2 * rate])

    def hear_room(self, level, seconds=3):
        ambient = dictate.Ambient()
        for _ in range(dictate.frames(seconds)):
            ambient.add(level)
        return ambient

    def test_room_level_is_unknown_until_it_was_heard(self):
        self.assertIsNone(self.hear_room(-60, 1).level())

    def test_louder_in_a_noisy_room_up_to_what_the_sink_allows(self):
        cases = (
            # room, sink volume, slider, expected dB
            (-60, 1.0, 6, 0),  # quiet: nothing
            (-40, 1.0, 6, 5),  # 10 dB over QUIET_ROOM, half of it
            (-20, 1.0, 6, 6),  # very loud: the slider's limit
            (-20, 0.5, 6, 3),  # half the volume, half the limit
            (-20, 1.0, 0, 0),  # slider off
            (-20, 0.0, 6, 0),  # muted
            (-20, None, 6, 0),  # the sink can't be told
            (-20, 1.5, 6, 6),  # above full counts as full
        )
        for room, volume, top, expected in cases:
            self.settings["noiseBoost"] = top
            with (
                patch.object(dictate, "ambient", self.hear_room(room)),
                patch.object(dictate, "sink_volume", return_value=volume),
            ):
                self.assertAlmostEqual(
                    dictate.noise_boost()[0], expected, msg=str((room, volume))
                )

    def test_phone_is_not_made_louder(self):
        with (
            patch.object(dictate, "ambient", self.hear_room(-20)),
            patch.object(dictate, "sink_volume", return_value=1.0),
            patch.object(dictate, "phone", True),
        ):
            self.assertEqual(dictate.noise_boost()[0], 0)

    def test_louder_keeps_samples_in_range(self):
        samples = np.array([0.0, 0.01, 0.5, -1.0], dtype=np.float32)
        self.assertIs(dictate.louder(samples, 0), samples)
        loud = dictate.louder(samples, 12)
        self.assertEqual(loud[0], 0)
        self.assertAlmostEqual(loud[1], 0.01 * 10 ** (12 / 20), places=3)
        self.assertTrue((np.abs(loud) <= 1).all())
        self.assertGreater(loud[2], 0.5)
        self.assertLess(loud[3], -0.5)
        # a small boost never makes anything quieter, and is exact below the knee
        small = dictate.louder(np.linspace(-1, 1, 201, dtype=np.float32), 0.1)
        self.assertTrue((np.abs(small) >= np.abs(np.linspace(-1, 1, 201)) - 1e-6).all())
        self.assertAlmostEqual(
            dictate.louder(np.float32([0.2]), 6)[0], 0.2 * 10 ** (6 / 20), places=5
        )

    def test_quiet_room_does_not_ask_the_sink(self):
        with (
            patch.object(dictate, "ambient", self.hear_room(-60)),
            patch.object(dictate, "sink_volume") as sink,
        ):
            self.assertEqual(dictate.noise_boost()[0], 0)
        sink.assert_not_called()

    def test_sink_volume_is_remembered_briefly(self):
        run = Mock(return_value=Mock(stdout="Volume: 0.45\n"))
        with patch.object(dictate.subprocess, "run", run):
            self.assertEqual(dictate.sink_volume(), 0.45)
            self.assertEqual(dictate.sink_volume(), 0.45)
            self.assertEqual(run.call_count, 1)
            self.now += dictate.SINK_CACHE
            dictate.sink_volume()
            self.assertEqual(run.call_count, 2)

    def test_sink_volume_reads_wpctl(self):
        for out, expected in (
            ("Volume: 0.45\n", 0.45),
            ("Volume: 0.45 [MUTED]\n", 0.0),
            ("", None),
        ):
            with patch.object(dictate.subprocess, "run", return_value=Mock(stdout=out)):
                self.assertEqual(dictate.read_sink_volume(), expected)
        with patch.object(dictate.subprocess, "run", side_effect=OSError):
            self.assertIsNone(dictate.read_sink_volume())

    def test_reply_is_louder_in_noise(self):
        class Done(BaseException):
            pass

        class Queue(dictate.queue.Queue):
            def get_nowait(self):
                if self.empty():
                    raise Done
                return super().get_nowait()

        rate = 1000
        audio = Mock(samples=[0.1] * rate, sample_rate=rate)
        self.speaker.tts = Mock(generate=Mock(return_value=audio))
        self.speaker.load = Mock()
        self.speaker.queue = Queue()
        self.speaker.queue.put((self.speaker.generation, "Here is one.", "reply-1"))
        with (
            patch.object(dictate, "ambient", self.hear_room(-20)),
            patch.object(dictate, "sink_volume", return_value=1.0),
            self.assertRaises(Done),
        ):
            self.speaker.run()
        pcm = np.frombuffer(self.player.stdin.write.call_args.args[0], "<i2")
        # 6 dB is about twice, softly limited
        self.assertAlmostEqual(pcm[-1] / 32767, 0.1 * 10 ** (6 / 20), places=3)

    def test_numeric_settings_accept_whole_numbers_and_stay_in_range(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "settings.json"
            for written, speed, pause in (
                ({"voiceSpeed": 1, "sentencePause": 0}, 1.0, 0.0),
                ({"voiceSpeed": 9, "sentencePause": -3}, 1.5, 0.0),
                ({"voiceSpeed": 10**400, "sentencePause": -(10**400)}, 1.1, 0.45),
                ({"voiceSpeed": "fast", "sentencePause": True}, 1.1, 0.45),
                ({}, 1.1, 0.45),
            ):
                path.write_text(json.dumps(written))
                reader = dictate.Settings(str(path))
                self.assertEqual(reader["voiceSpeed"], speed)
                self.assertEqual(reader["sentencePause"], pause)

    def read(self, sentence, reply, settings=None):
        """Run the speaker over one sentence, the user starting to speak
        while it is made and going on for three sleeps, settings changing
        to these at the first; returns how many writes they spoke over."""

        class Done(BaseException):
            pass

        class Queue(dictate.queue.Queue):
            def get_nowait(self):
                if self.empty():
                    raise Done
                return super().get_nowait()

        rate = 1000
        audio = Mock(samples=[0.5] * rate, sample_rate=rate)

        def generate(text, **kwargs):
            if text == sentence:  # not the warm-up
                dictate.recording = True
            return audio

        self.speaker.tts = Mock(generate=Mock(side_effect=generate))
        self.speaker.load = Mock()
        self.speaker.queue = Queue()
        self.speaker.queue.put((self.speaker.generation, sentence, reply))
        # Idle with nothing queued: what is left of the run would wait on it.
        self.speaker.queued = Mock(wait=Mock(side_effect=Done))
        sleeps, over = [], []

        def sleep(seconds):
            sleeps.append(seconds)
            self.settings.update(settings or {})
            if len(sleeps) >= 3:
                dictate.recording = False

        self.player.stdin.write.side_effect = lambda pcm: over.append(dictate.recording)
        with (
            patch.object(dictate.time, "sleep", side_effect=sleep),
            patch.object(self.speaker, "start_player", return_value=self.player),
            self.assertRaises(Done),
        ):
            self.speaker.run()
        return sum(over)

    def test_a_reply_made_as_the_user_starts_speaking_waits_for_them(self):
        self.speaker.player = None
        self.assertEqual(self.read("Done.", "reply-2"), 0)
        self.assertEqual(self.speaker.played[-1], ("Done.", "reply-2", 1.0))

    def test_a_new_reply_does_not_follow_one_read_over_the_user(self):
        self.now = 8  # reply-1 has played out, and the pause after it
        self.assertEqual(self.read("Done.", "reply-2"), 0)
        self.player.stdin.close.assert_called_once()
        self.assertEqual(self.speaker.played[-1], ("Done.", "reply-2", 1.0))

    def test_a_reply_being_read_goes_on_over_speech(self):
        self.assertEqual(self.read("More.", "reply-1"), 1)
        self.player.stdin.close.assert_not_called()

    def test_a_reply_run_dry_waits_for_speech_begun_in_the_silence(self):
        self.now = 6  # its next sentence took a second longer to make
        self.assertEqual(self.read("More.", "reply-1"), 0)

    def test_reading_switched_off_drops_the_waiting_sentence(self):
        self.speaker.player = None
        self.assertEqual(self.read("Done.", "reply-2", {"readAloud": False}), 0)
        self.assertEqual(self.player.stdin.write.call_count, 0)

    def test_a_reply_not_begun_is_dropped_the_one_read_reads_on(self):
        generation = self.speaker.generation
        for sentence, reply in (
            ("And more.", "reply-1"),
            ("Later.", "reply-2"),
            ("Repeated.", None),
        ):
            self.speaker.queue.put((generation, sentence, reply))
        self.speaker.queue.put((generation - 1, "Stale.", "reply-1"))
        self.speaker.making = ("Being made.", "reply-3")
        self.assertTrue(self.speaker.drop_unheard())
        self.assertNotEqual(self.speaker.generation, generation)  # drops reply-3
        queued = []
        while not self.speaker.queue.empty():
            queued.append(self.speaker.queue.get_nowait())
        self.assertEqual(
            queued,
            [
                (self.speaker.generation, "And more.", "reply-1"),
                (self.speaker.generation, "Repeated.", None),
            ],
        )

    def test_nothing_unheard_leaves_the_reading_alone(self):
        generation = self.speaker.generation
        self.speaker.queue.put((generation, "And more.", "reply-1"))
        self.speaker.making = ("Still more.", "reply-1")
        self.assertFalse(self.speaker.drop_unheard())
        self.assertEqual(self.speaker.generation, generation)
        self.assertEqual(self.speaker.queue.qsize(), 1)

    def test_worker_passes_live_match_to_judge(self):
        seen = []

        def judge(audio, *args, live=False, on_voice=None, **kwargs):
            seen.append((live, callable(on_voice)))
            return "", [], False

        live = self.segment(self.frame, 0)._replace(live=True)
        self.run_worker(live, judge=judge)
        self.assertEqual(seen, [(True, True)])

    def test_source_change_discards_held_audio(self):
        first = self.segment(self.frame, 0)
        second = self.segment(self.frame * 2, 1)
        heard = []

        def judge(audio, *args, **kwargs):
            heard.append(audio)
            return "", [{"text": "word"}], len(heard) == 1

        dictate.commits_queued = 1
        self.run_worker(first, dictate.SOURCE_CHANGED, second, judge=judge)
        self.assertEqual(dictate.commits_queued, 0)
        self.assertEqual(len(heard), 2)
        np.testing.assert_array_equal(heard[1], second.audio)

    def test_coordinator_message_without_match_and_manual_stop(self):
        voice = dictate.Voice.__new__(dictate.Voice)
        voice.speaker = self.speaker
        voice.fresh = set()
        voice.send = Mock()
        utterance = dictate.Utterance()
        with (
            patch.object(dictate, "voice", voice),
            patch.object(dictate.args, "file", "test.wav"),
            patch.object(dictate.args, "coordinator_thread", "thread"),
            patch.object(dictate, "clean", side_effect=lambda text: text),
        ):
            utterance.add(self.frame, "Keep working.", 0, 1)
            utterance.commit()
        voice.send.assert_called_once()
        self.player.kill.assert_not_called()
        self.settings["voiceProfile"] = False
        self.assertTrue(voice.playback("stop"))
        self.player.kill.assert_called_once()


class DuckVolumeTests(unittest.TestCase):
    def test_restores_exact_gain_on_end_disable_error_and_player_change(self):
        first, second = ("first", 0, 1), ("second", 1, 2)
        for reason in ("end", "disable", "error", "player change"):
            with self.subTest(reason=reason):
                settings = dictate.SWITCHES.copy()
                gains = {"first": 0.65, "second": 1.1, "sink": 0.7}
                current = Mock(return_value=first)
                with patch.object(threading.Thread, "start"):
                    ducking = dictate.StreamDucking(current)

                def set_gain(name, value):
                    gains[name] = value
                    if reason == "error" and value == 0.65 * dictate.DUCK_GAIN:
                        raise TimeoutError("failed after applying gain")

                def finish(_):
                    self.assertAlmostEqual(gains["first"], 0.65 * dictate.DUCK_GAIN)
                    if reason == "end":
                        ducking.set_target(None)
                    elif reason == "disable":
                        settings["voiceProfile"] = False
                    elif reason == "player change":
                        ducking.set_target(second)
                        current.return_value = second

                ducking.set_target(first)
                ducking.event = Mock()

                def wait(timeout):
                    if ducking.event.wait.call_count == 1:
                        finish(timeout)
                    else:
                        raise StopIteration

                ducking.event.wait.side_effect = wait
                with (
                    patch.object(dictate, "settings", settings),
                    patch.object(ducking, "gain", side_effect=gains.get),
                    patch.object(ducking, "set_gain", side_effect=set_gain),
                    self.assertRaises(StopIteration),
                ):
                    ducking.run()
                self.assertAlmostEqual(gains["first"], 0.65)
                expected = 1.1 * dictate.DUCK_GAIN if reason == "player change" else 1.1
                self.assertAlmostEqual(gains["second"], expected)
                self.assertAlmostEqual(gains["sink"], 0.7)

    def test_retries_a_failed_gain_lookup_while_target_is_current(self):
        target = ("first", 0, 1)
        gains = {"first": 0.65}
        with patch.object(threading.Thread, "start"):
            ducking = dictate.StreamDucking(Mock(return_value=target))
        ducking.set_target(target)
        ducking.event = Mock()
        lookups = [subprocess.TimeoutExpired("pw-dump", 0.25), None]
        now = [0.0]

        def gain(name):
            if lookups:
                result = lookups.pop(0)
                if isinstance(result, Exception):
                    raise result
            return gains[name]

        def wait(timeout):
            now[0] += 1
            if now[0] > 3:
                raise StopIteration

        def set_gain(name, value):
            gains[name] = value

        ducking.event.wait.side_effect = wait
        with (
            patch.object(dictate, "settings", dictate.SWITCHES.copy()),
            patch.object(dictate.time, "monotonic", side_effect=lambda: now[0]),
            patch.object(ducking, "gain", side_effect=gain),
            patch.object(ducking, "set_gain", side_effect=set_gain),
            self.assertRaises(StopIteration),
        ):
            ducking.run()
        self.assertAlmostEqual(gains["first"], 0.65 * dictate.DUCK_GAIN)

    def test_each_target_gets_its_own_retries(self):
        first, second = ("first", 0, 1), ("second", 1, 2)
        gains = {"second": 1.0}
        current = Mock(return_value=first)
        with patch.object(threading.Thread, "start"):
            ducking = dictate.StreamDucking(current)
        ducking.set_target(first)
        ducking.event = Mock()
        calls = {"first": 0, "second": 0}
        now = [0.0]

        def gain(name):
            calls[name] += 1
            if name == "first" or calls["second"] == 1:
                raise subprocess.TimeoutExpired("pw-dump", 0.25)
            return gains[name]

        def wait(timeout):
            now[0] += 1
            if calls["first"] == dictate.DUCK_TRIES - 1:
                ducking.target = second
                current.return_value = second
            if now[0] > 20:
                raise StopIteration

        def set_gain(name, value):
            gains[name] = value

        ducking.event.wait.side_effect = wait
        with (
            patch.object(dictate, "settings", dictate.SWITCHES.copy()),
            patch.object(dictate.time, "monotonic", side_effect=lambda: now[0]),
            patch.object(ducking, "gain", side_effect=gain),
            patch.object(ducking, "set_gain", side_effect=set_gain),
            self.assertRaises(StopIteration),
        ):
            ducking.run()
        self.assertAlmostEqual(gains["second"], dictate.DUCK_GAIN)


class FakePipeWire:
    """Nodes as pw-dump lists them, whose Props volume set_gain changes."""

    def __init__(self):
        self.nodes = {}  # id -> node
        self.fail = None  # "before" or "after" applying, for the next write
        self.writes = []

    def add(self, id, serial, name, volume=1.0, **props):
        self.nodes[id] = {
            "id": id,
            "type": "PipeWire:Interface:Node",
            "info": {
                "props": {
                    "object.serial": serial,
                    "node.name": name,
                    "media.class": "Stream/Output/Audio",
                    **props,
                },
                "params": {"Props": [{"volume": volume}]},
            },
        }

    def volume(self, id):
        return self.nodes[id]["info"]["params"]["Props"][0]["volume"]

    def set_volume(self, id, volume):
        self.nodes[id]["info"]["params"]["Props"][0]["volume"] = volume

    def dump(self):
        core = {"id": 0, "type": "PipeWire:Interface:Core", "info": {}}
        return [core, *copy.deepcopy(list(self.nodes.values()))]

    def set_gain(self, name, gain):
        fail, self.fail = self.fail, None
        if fail == "before":
            raise subprocess.TimeoutExpired("pw-cli", 0.25)
        self.writes.append((int(name), gain))
        self.set_volume(int(name), gain)
        if fail == "after":
            raise subprocess.TimeoutExpired("pw-cli", 0.25)


class OthersDuckingTests(unittest.TestCase):
    LOW = 20 * math.log10(dictate.OTHERS_GAIN)

    def setUp(self):
        self.pw = pw = FakePipeWire()
        pw.add(40, 140, "Firefox")
        pw.add(41, 141, "Signal", 0.8, **{"media.role": "Communication"})
        pw.add(42, 142, "auto-dictate-voice-abc", 0.8)
        pw.add(43, 143, "auto-dictate-working")
        pw.add(44, 144, "echo-cancel-playback", **{"node.link-group": "ec"})
        pw.add(45, 145, "loopback", **{"node.passive": "true"})
        pw.add(46, 146, "virtual", **{"node.virtual": True})
        pw.add(47, 147, "monitor", **{"stream.monitor": "true"})
        pw.add(48, 148, "speakers", **{"media.class": "Audio/Sink"})
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.file = Path(directory.name) / "ducked.json"
        for target, name, value in (
            (dictate, "pw_dump", pw.dump),
            (dictate, "DUCKED_FILE", self.file),
            (dictate, "log", Mock()),
            (dictate.StreamDucking, "set_gain", staticmethod(pw.set_gain)),
        ):
            context = patch.object(target, name, value)
            context.start()
            self.addCleanup(context.stop)
        self.ducking = self.make()

    def make(self):
        with patch.object(threading.Thread, "start"):
            return dictate.OthersDucking()

    def lower(self, ducking=None):
        ducking = ducking or self.ducking
        ducking.level = self.LOW
        ducking.apply(True)

    def restore(self, ducking=None):
        ducking = ducking or self.ducking
        ducking.level = 0.0
        ducking.apply(False)

    def assertVolumes(self, expected):
        for id, volume in expected.items():
            self.assertAlmostEqual(self.pw.volume(id), volume, msg=id)

    def test_lowers_only_other_apps_playback_and_restores_it(self):
        self.lower()
        gain = dictate.OTHERS_GAIN
        # A call's Communication role is no exemption.
        self.assertVolumes({40: gain, 41: 0.8 * gain})
        self.assertVolumes({42: 0.8, 43: 1, 44: 1, 45: 1, 46: 1, 47: 1, 48: 1})
        self.assertTrue(self.file.exists())
        self.restore()
        self.assertVolumes({40: 1, 41: 0.8})
        self.assertEqual(self.ducking.streams, {})
        self.assertFalse(self.file.exists())

    def test_a_volume_changed_while_lowered_is_left_alone(self):
        self.lower()
        self.pw.set_volume(40, 0.5)  # the user or the app, meanwhile
        self.ducking.apply(True)
        self.ducking.level = self.LOW / 2
        self.ducking.apply(False)
        self.restore()
        self.assertVolumes({40: 0.5, 41: 0.8})

    def test_a_reused_id_is_not_restored(self):
        self.lower()
        del self.pw.nodes[40]
        self.pw.add(40, 900, "Firefox", 0.3)  # a new stream, the same id
        self.restore()
        self.assertVolumes({40: 0.3, 41: 0.8})
        self.assertNotIn(40, [id for id, _ in self.pw.writes[-1:]])

    def test_a_stream_gone_is_forgotten(self):
        self.lower()
        del self.pw.nodes[40]
        self.restore()
        self.assertEqual(self.ducking.streams, {})
        self.assertVolumes({41: 0.8})

    def test_a_write_that_failed_after_applying_is_not_taken_for_the_users(self):
        self.pw.fail = "after"
        self.lower()
        self.restore()
        self.assertVolumes({40: 1, 41: 0.8})

    def test_a_failed_restore_is_retried(self):
        self.lower()
        self.pw.fail = "before"
        self.restore()
        self.assertEqual(len(self.ducking.streams), 1)
        self.assertTrue(self.file.exists())
        self.ducking.apply(False)
        self.assertVolumes({40: 1, 41: 0.8})
        self.assertFalse(self.file.exists())

    def test_pw_dump_failing_forgets_nothing(self):
        self.lower()
        with patch.object(dictate, "pw_dump", return_value=[]):
            with self.assertRaises(OSError):
                self.ducking.apply(False)
        self.assertEqual(len(self.ducking.streams), 2)

    def test_a_restart_restores_what_a_crash_left_lowered(self):
        self.lower()
        self.pw.add(49, 149, "mpv", 0.6)  # opened after the crash
        restarted = self.make()
        restarted.recover()
        restarted.apply(False)
        self.assertVolumes({40: 1, 41: 0.8, 49: 0.6})
        self.assertFalse(self.file.exists())

    def test_a_restart_after_pipewire_restarted_touches_nothing(self):
        self.lower()
        self.pw.nodes.clear()  # serials count from the start again
        self.pw.add(60, 140, "Firefox", 0.2)
        self.pw.add(41, 141, "Spotify", 0.16)
        restarted = self.make()
        restarted.recover()
        restarted.apply(False)
        self.assertVolumes({60: 0.2, 41: 0.16})
        self.assertFalse(self.file.exists())

    def test_shutdown_restores_at_once_and_lowers_nothing_after(self):
        self.lower()
        self.ducking.shutdown()
        self.assertVolumes({40: 1, 41: 0.8})
        self.lower()
        self.assertVolumes({40: 1, 41: 0.8})

    def run_loop(self, script):
        """Run run() on a fake clock; `script` maps seconds to a callback."""
        ducking, now, seen = self.ducking, [0.0], []
        pending = sorted(script.items())

        def wait(timeout):
            step = 0.05 if timeout is None else min(timeout, 0.05)
            now[0] += step
            while pending and pending[0][0] <= now[0]:
                pending.pop(0)[1]()
            seen.append((now[0], ducking.level, self.pw.volume(40)))
            if not pending:
                raise StopIteration

        ducking.event = Mock()
        ducking.event.wait.side_effect = wait
        with (
            patch.object(dictate.time, "monotonic", side_effect=lambda: now[0]),
            self.assertRaises(StopIteration),
        ):
            ducking.run()
        return seen

    def test_fades_down_holds_through_a_gap_and_releases(self):
        ducking = self.ducking
        ducking.lower("reply", True)
        seen = self.run_loop(
            {
                1.0: lambda: ducking.lower("reply", False),
                1.3: lambda: ducking.lower("reply", True),  # resumed within the hold
                2.0: lambda: ducking.lower("reply", False),
                4.0: lambda: None,
            }
        )
        volumes = {round(t, 2): v for t, _, v in seen}
        gain = dictate.OTHERS_GAIN
        self.assertGreater(volumes[0.1], 0.5)  # faded, not cut
        self.assertAlmostEqual(volumes[0.5], gain)
        self.assertTrue(
            all(abs(v - gain) < 1e-9 for t, v in volumes.items() if 0.5 <= t <= 2.4)
        )
        self.assertLess(volumes[2.8], 1)  # released over OTHERS_RELEASE...
        self.assertAlmostEqual(volumes[3.5], 1)  # ...and restored
        self.assertEqual(ducking.streams, {})

    def test_speech_lowers_holds_between_segments_and_releases(self):
        ducking = self.ducking
        ducking.lower("speech", True)
        seen = self.run_loop(
            {
                1.0: lambda: ducking.lower("speech", False, dictate.OTHERS_SPEECH_HOLD),
                2.2: lambda: ducking.lower("speech", True),  # the next sentence
                3.0: lambda: ducking.lower("speech", False, dictate.OTHERS_SPEECH_HOLD),
                6.0: lambda: None,
            }
        )
        volumes = {round(t, 2): v for t, _, v in seen}
        gain = dictate.OTHERS_GAIN
        self.assertTrue(
            all(abs(v - gain) < 1e-9 for t, v in volumes.items() if 0.5 <= t <= 4.4)
        )
        self.assertLess(volumes[4.8], 1)
        self.assertAlmostEqual(volumes[5.5], 1)
        self.assertEqual(ducking.streams, {})

    def test_a_reply_cut_by_speech_and_resumed_keeps_others_down(self):
        ducking = self.ducking
        ducking.lower("reply", True)

        def barge_in():
            ducking.lower("reply", False)  # hold() closes the player...
            ducking.lower("speech", True)  # ...as the live check matched

        seen = self.run_loop(
            {
                1.0: barge_in,
                2.0: lambda: ducking.lower("speech", False, dictate.OTHERS_SPEECH_HOLD),
                2.5: lambda: ducking.lower("reply", True),  # a backchannel: read on
                4.0: lambda: ducking.lower("reply", False),
                6.0: lambda: None,
            }
        )
        volumes = {round(t, 2): v for t, _, v in seen}
        gain = dictate.OTHERS_GAIN
        self.assertTrue(
            all(abs(v - gain) < 1e-9 for t, v in volumes.items() if 0.5 <= t <= 4.4)
        )
        self.assertAlmostEqual(volumes[5.5], 1)

    def test_a_stream_taken_back_is_lowered_again_in_the_next_reply(self):
        del self.pw.nodes[41]  # Firefox the only one lowered
        ducking = self.ducking
        ducking.lower("reply", True)

        def take_back():
            self.pw.set_volume(40, 0.5)

        def next_reply():
            self.assertEqual(ducking.ignored, set())
            ducking.lower("reply", True)

        seen = self.run_loop(
            {
                0.6: take_back,
                1.0: lambda: ducking.lower("reply", False),
                3.0: next_reply,
                3.6: lambda: None,
            }
        )
        self.assertAlmostEqual(seen[-1][2], 0.5 * dictate.OTHERS_GAIN)

    def test_the_volume_is_saved_before_it_is_set(self):
        saved = []

        def set_gain(name, gain):
            # What a restart would see if this were where it crashed.
            record = {s["id"]: s["expect"] for s in json.loads(self.file.read_text())}
            saved.append(any(abs(v - gain) < 1e-9 for v in record[int(name)]))
            self.pw.set_volume(int(name), gain)

        with patch.object(dictate.StreamDucking, "set_gain", staticmethod(set_gain)):
            self.lower()
        self.assertEqual(saved, [True, True])

    def test_nothing_is_set_that_could_not_be_saved(self):
        with patch.object(Path, "write_text", side_effect=OSError("disk full")):
            self.lower()
        self.assertEqual(self.pw.writes, [])
        self.assertVolumes({40: 1, 41: 0.8})

    def test_speaker_lowers_others_while_its_player_is_open(self):
        with patch.object(threading.Thread, "start"):
            speaker = dictate.Speaker(".", dictate.OthersDucking())
        speaker.player = Mock()
        speaker.others.lower("reply", True)
        with speaker.lock:
            speaker.close()
        self.assertNotIn("reply", speaker.others.reasons)
        self.assertGreater(speaker.others.until, 0)


ENGLISH = "this is a test of dictation".split()
GERMAN = "ich habe heute leider keine zeit".split()


class Transcribe:
    def __init__(self, said=ENGLISH, language=None):
        self.said, self.sent, self.language = said, [], language

    def send(self, audio):
        self.sent.append(len(audio))

    def receive(self):
        return (
            " ".join(self.said).capitalize() + ".",
            [
                {"text": w, "t0": i * 100, "t1": i * 100 + 90, "p": 0.99}
                for i, w in enumerate(self.said)
            ],
            self.language,
        )


class Listener:
    def __init__(self, similar, profile=True):
        self.profile = np.ones(3) if profile else None
        self.value = similar
        self.similar_calls = 0
        self.passed = []

    def similar(self, audio):
        self.similar_calls += 1
        return self.value

    def __call__(self, audio, similar=None):
        self.passed.append(similar)
        if similar is None and self.profile is not None:
            similar = self.value
        return similar, 20.0


class Identifier:
    """German, if any word is; split between Swedish and Dutch for "sv"."""

    def rank(self, text):
        words = set(dictate.WORD.findall(text.lower()))
        if words & set(GERMAN):
            return [("de", 0.999), ("nl", 0.001), ("en", 0.0)]
        if "sv" in words:
            return [("sv", 0.6), ("nl", 0.395), ("en", 0.005)]
        return [("en", 0.99), ("de", 0.01)]

    def classify(self, text):
        return self.rank(text)[0]


class JudgeTests(unittest.TestCase):
    def setUp(self):
        for name, value in (
            ("other_recorder", Mock(return_value=None)),
            ("log", Mock()),
            ("voice", None),
        ):
            context = patch.object(dictate, name, value)
            context.start()
            self.addCleanup(context.stop)

    def judge(self, listener, transcribe=None, voice_profile=True, **kwargs):
        settings = {**dictate.SWITCHES, "voiceProfile": voice_profile}
        transcribe = transcribe or Transcribe()
        reports = []
        with patch.object(dictate, "settings", settings):
            out = dictate.judge(
                np.zeros(32000, dtype=np.int16),
                "turn 0.9",
                transcribe,
                listener,
                Identifier(),
                set(ENGLISH),
                lambda *r: reports.append(r),
                **kwargs,
            )
        return out, transcribe, reports

    def test_other_voice_not_transcribed(self):
        out, t, reports = self.judge(Listener(0.1))
        self.assertEqual(t.sent, [])
        self.assertEqual(out, (None, [], False))
        self.assertEqual(reports[0][:2], ("skipped", "voice profile 0.10"))

    def test_other_voice_joining_an_utterance_not_transcribed(self):
        out, t, _ = self.judge(Listener(0.1), before=np.zeros(16000, np.int16))
        self.assertEqual(t.sent, [])
        self.assertIsNone(out[0])

    def test_user_transcribed_once_similar_reused(self):
        listener = Listener(0.6)
        _, t, reports = self.judge(listener)
        self.assertEqual(t.sent, [32000])
        self.assertEqual(listener.similar_calls, 1)
        self.assertEqual(listener.passed, [0.6])
        self.assertEqual(reports[0][0], "typed")

    def test_profile_switched_off_still_transcribes(self):
        listener = Listener(0.1)
        _, t, reports = self.judge(listener, voice_profile=False)
        self.assertEqual(t.sent, [32000])
        self.assertEqual(listener.similar_calls, 0)
        self.assertEqual(reports[0][0], "typed")

    def test_no_profile_transcribes(self):
        _, t, reports = self.judge(Listener(None, profile=False))
        self.assertEqual(t.sent, [32000])
        self.assertEqual(reports[0][0], "typed")

    def test_live_match_skips_gate_full_check_still_decides(self):
        listener = Listener(0.1)
        out, t, reports = self.judge(listener, live=True)
        self.assertEqual(t.sent, [32000])
        self.assertEqual(listener.similar_calls, 0)
        self.assertIsNone(out[0])
        self.assertEqual(reports[0][:2], ("skipped", "voice profile 0.10"))

    def test_unfinished_german_dropped_not_held(self):
        out, _, reports = self.judge(Listener(0.6), Transcribe(GERMAN), unfinished=True)
        self.assertIsNone(out[0])
        self.assertFalse(out[2])
        self.assertEqual(reports[0][0], "skipped")
        self.assertTrue(
            reports[0][1].endswith("clearly not English, de 1.00, en 0.000")
        )

    def test_unfinished_text_split_between_languages_dropped(self):
        said = ["sv", "kommer", "inte", "hit", "idag"]
        out, _, reports = self.judge(Listener(0.6), Transcribe(said), unfinished=True)
        self.assertIsNone(out[0])
        self.assertEqual(reports[0][0], "skipped")

    def test_unfinished_english_with_unlisted_word_typed(self):
        said = ["this", "is", "a", "test", "of", "flurbing"]
        out, _, reports = self.judge(Listener(0.6), Transcribe(said), unfinished=True)
        self.assertEqual(out[0], "This is a test of flurbing.")
        self.assertEqual(reports[0][0], "typed")

    def test_unsure_unfinished_german_dropped_utterance_left_open(self):
        transcribe = Transcribe(GERMAN)
        transcribe.receive = lambda: (
            "Ich habe heute leider keine zeit.",
            [{"text": w, "t0": 0, "t1": 90, "p": 0.5} for w in GERMAN],
            None,
        )
        out, _, reports = self.judge(Listener(0.6), transcribe, unfinished=True)
        self.assertEqual(out[:3], ("", out[1], False))
        self.assertEqual(reports[0][0], "skipped")

    def test_unfinished_short_text_still_held(self):
        out, _, reports = self.judge(
            Listener(0.6), Transcribe(["ich", "habe"]), unfinished=True
        )
        self.assertTrue(out[2])
        self.assertEqual(reports[0][0], "held")

    def test_joined_segment_returns_its_own_words(self):
        transcribe = Transcribe(["look", "at", "it", "too"])
        transcribe.receive = lambda: (
            "Look at it, too.",
            [
                {"text": w, "t0": t, "t1": t + 200, "p": 0.99}
                for w, t in (("Look", 0), ("at", 300), ("it,", 600), ("too.", 2100))
            ],
            None,
        )
        out, t, reports = self.judge(
            Listener(0.6), transcribe, before=np.zeros(32000, np.int16)
        )
        self.assertEqual(t.sent, [64000])
        self.assertEqual(out[0], "too.")
        self.assertEqual(out[1], [{"text": "too.", "t0": 100, "t1": 300, "p": 0.99}])
        self.assertEqual(reports[0][0], "typed")

    def test_joined_segment_is_no_command_when_judged_alone(self):
        transcribe = Transcribe(["stop"])
        replies = iter(
            [
                ("", [], None),
                ("Stop.", [{"text": "Stop.", "t0": 0, "t1": 90, "p": 0.5}], None),
            ]
        )
        transcribe.receive = lambda: next(replies)
        with patch.object(dictate, "voice", Mock()):
            out, _, reports = self.judge(
                Listener(0.6), transcribe, before=np.zeros(16000, np.int16)
            )
        self.assertEqual(out[0], "")
        self.assertEqual(reports[0][0], "skipped")

    def test_finished_german_skipped_as_before(self):
        out, _, reports = self.judge(Listener(0.6), Transcribe(GERMAN))
        self.assertIsNone(out[0])
        self.assertEqual(reports[0][0], "skipped")
        self.assertNotIn("clearly", reports[0][1])

    def test_language_score_logged_never_decides(self):
        for said, score, verdict in (
            (GERMAN, 3.0, "skipped"),
            (ENGLISH, -5.0, "typed"),
            (ENGLISH, None, "typed"),
        ):
            with self.subTest(score=score):
                dictate.log.reset_mock()
                language = ("probe@0123abcd", score)
                _, _, reports = self.judge(Listener(0.6), Transcribe(said, language))
                self.assertEqual(reports[0][0], verdict)
                self.assertEqual(reports[0][4], language)
                logged = "none" if score is None else f"{score:+.3f}"
                self.assertIn(f"C50 20, lang probe@0123abcd {logged}", reports[0][3])
                self.assertIn(reports[0][3], dictate.log.call_args.args[0])

    def test_no_probe_no_language(self):
        _, _, reports = self.judge(Listener(0.6))
        self.assertIsNone(reports[0][4])
        self.assertNotIn("lang", reports[0][3])


class LanguageProbeTests(unittest.TestCase):
    MODEL = "parakeet-ultra-Q8_0.gguf"

    def probe(self, **data):
        data = {"model": self.MODEL, "coef": [1.0, -2.0], "intercept": 0.5} | data
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(data, f)
        self.addCleanup(Path(f.name).unlink)
        return dictate.LanguageProbe(f.name, self.MODEL)

    def test_linear_score_standardised(self):
        probe = self.probe(name="fleurs", mean=[1.0, 1.0], scale=[2.0, 0.5])
        # 0.5 + 1 * (3 - 1) / 2 - 2 * (2 - 1) / 0.5
        self.assertAlmostEqual(probe([3.0, 2.0]), -2.5)
        self.assertRegex(probe.scorer, r"^fleurs@[0-9a-f]{8}$")

    def test_scorer_changes_with_the_weights(self):
        self.assertNotEqual(
            self.probe(name="p").scorer, self.probe(name="p", intercept=1).scorer
        )

    def test_refuses_another_model_or_bad_weights(self):
        for data in (
            {"model": "parakeet-tdt-0.6b-v3.gguf"},
            {"mean": [0.0]},
            {"scale": [1.0, 0.0]},
            {"coef": [1.0, float("nan")]},
        ):
            with self.subTest(data=data), self.assertRaises(ValueError):
                self.probe(**data)

    def test_features_must_fit(self):
        probe = self.probe()
        for features in ([1.0], [1.0, float("nan")], [[1.0, 2.0]]):
            with self.subTest(features=features), self.assertRaises(ValueError):
                probe(features)

    def test_reply_without_features_or_failing_scores_none(self):
        parakeet = dictate.Parakeet.__new__(dictate.Parakeet)
        parakeet.probe = None
        self.assertIsNone(parakeet.language({"encoder_mean": [1.0, 2.0]}))
        parakeet.probe = self.probe()
        scorer = parakeet.probe.scorer
        with patch.object(dictate, "log", Mock()):
            self.assertEqual(parakeet.language({}), (scorer, None))
            self.assertEqual(parakeet.language({"encoder_mean": [1.0]}), (scorer, None))
        self.assertEqual(parakeet.language({"encoder_mean": [1.0, 0.0]}), (scorer, 1.5))


class UtteranceTests(unittest.TestCase):
    def setUp(self):
        self.typed = []
        for name, value in (
            ("settings", dictate.SWITCHES.copy()),
            ("log", Mock()),
            ("voice", None),
            ("clean", lambda text: text),
            ("sway_nodes", Mock(return_value=[{"id": 1, "focused": True}])),
            ("type_text", lambda old, new: self.typed.append((old, new)) or True),
            ("press_enter", Mock(return_value=True)),
        ):
            context = patch.object(dictate, name, value)
            context.start()
            self.addCleanup(context.stop)
        self.audio = np.zeros(dictate.FRAME, np.int16)

    def test_dictation_is_appended_never_rewritten(self):
        utterance = dictate.Utterance()
        utterance.add(self.audio, "I want to.", 0, 10)
        utterance.add(self.audio, "change it.", 20, 30, joined=True)
        self.assertEqual(
            self.typed,
            [("", "I want to. "), ("I want to. ", "I want to. change it. ")],
        )
        self.assertEqual(len(utterance.audio), 2 * dictate.FRAME)

    def test_send_it_presses_enter_after_the_text(self):
        utterance = dictate.Utterance()
        utterance.add(self.audio, "Fix the tests.", 0, 10)
        utterance.add(self.audio, "Send it.", 20, 30)
        self.assertEqual(self.typed[-1], ("Fix the tests. ", "Fix the tests."))
        dictate.press_enter.assert_called_once()

    def test_send_it_after_a_filler_leaves_no_space(self):
        utterance = dictate.Utterance()
        utterance.add(self.audio, "Fix the tests.", 0, 10)
        with patch.object(dictate, "clean", lambda text: text.removeprefix("Um, ")):
            utterance.add(self.audio, "Um, send it.", 20, 30)
        self.assertEqual(self.typed[-1], ("Fix the tests. ", "Fix the tests."))
        dictate.press_enter.assert_called_once()

    def test_turn_after_a_commit_starts_its_own_context(self):
        utterance = dictate.Utterance()
        utterance.add(self.audio, "First turn.", 0, 10)
        utterance.committed = True
        utterance.add(self.audio, "Second turn.", 20, 30)
        self.assertEqual(len(utterance.audio), dictate.FRAME)

    def test_context_is_capped(self):
        utterance = dictate.Utterance()
        long = np.zeros(dictate.MAX_CONTEXT * dictate.FRAME, np.int16)
        utterance.add(long, "A long one.", 0, 10)
        utterance.add(self.audio, "and more.", 20, 30, joined=True)
        self.assertEqual(len(utterance.audio), dictate.FRAME)

    def test_spoken_segments_make_one_message(self):
        voice = Mock()
        voice.target.return_value = "thread"
        voice.fresh = set()
        voice.playback.return_value = False
        with (
            patch.object(dictate, "voice", voice),
            patch.object(dictate.args, "file", "test.wav"),
            patch.object(dictate.args, "coordinator_thread", "id"),
        ):
            utterance = dictate.Utterance()
            utterance.add(self.audio, "Look at the logs.", 0, 10)
            utterance.add(self.audio, "and the tests.", 20, 30, joined=True)
            utterance.commit()
        self.assertEqual(self.typed, [])
        self.assertEqual(
            voice.send.call_args.args[0],
            "Look at the logs. and the tests.\n\n" + dictate.SPOKEN,
        )

    def test_stop_is_sent_to_a_thread_not_read_aloud_unless_a_reply_is_read(self):
        for title, busy, read in (
            ("nixfiles / Fix it", False, False),
            ("nixfiles / Fix it", True, True),
            ("coordinator / Plans", False, True),
        ):
            voice = Mock()
            voice.speaker.busy = busy
            voice.target.return_value = title
            voice.reads.side_effect = lambda name: name.startswith("coordinator /")
            voice.fresh = set()
            voice.playback.return_value = True
            with (
                self.subTest(title=title, busy=busy),
                patch.object(dictate, "voice", voice),
                patch.object(dictate, "phone", False),
            ):
                utterance = dictate.Utterance()
                utterance.add(self.audio, "Stop.", 0, 10)
                utterance.commit()
                self.assertEqual(voice.playback.called, read)
                self.assertEqual(voice.send.called, not read)
                if not read:
                    self.assertEqual(
                        voice.send.call_args.args[:2],
                        ("Stop.\n\n" + dictate.SPOKEN, title),
                    )


class CueTests(unittest.TestCase):
    """The warning cue is as short and soft as the send chime, and differs
    from it in its notes alone."""

    def play(self, *notes):
        speaker = dictate.Speaker.__new__(dictate.Speaker)
        player = Mock()
        with (
            patch.object(dictate, "settings", dictate.SWITCHES.copy()),
            patch.object(dictate, "lead_seconds", return_value=0),
            patch.object(dictate.Speaker, "start_player", return_value=player),
            patch.object(dictate.threading, "Thread"),
        ):
            speaker.cue(*notes)
        return np.frombuffer(player.stdin.write.call_args.args[0], dtype="<i2")

    def test_warning_has_the_length_and_level_of_the_send_chime(self):
        send, warn = self.play(), self.play(dictate.WARN_NOTES)
        self.assertEqual(len(warn), len(send))
        self.assertAlmostEqual(abs(warn).max(), abs(send).max(), delta=300)

    def test_warning_falls_below_the_send_chime(self):
        first, second = dictate.WARN_NOTES
        self.assertGreater(first, second)
        self.assertLess(first, 660)


class ReplyReadingTests(unittest.TestCase):
    """Voice mode reads each message of the thread once it is finished."""

    def read(self, send=False, last_status="completed", spoken=True, wake_source=None):
        voice = dictate.Voice.__new__(dictate.Voice)
        voice.lock = threading.Lock()
        voice.thread, voice.after, voice.sent, voice.aloud = (
            (None, "thread"),
            -1,
            1,
            True,
        )
        voice.spoken, voice.reply = set(), ""
        voice.speaker = Mock()
        voice.sent_event = Mock()
        voice.sent_event.wait.side_effect = StopIteration  # one pass only

        def item(position, kind, text, status="completed"):
            return {
                "position": position,
                "itemId": f"item-{position}",
                "type": kind,
                "status": status,
                "text": text,
            }

        def call(*_):
            if send:  # a message is sent while this read is under way
                voice.sent = 2
            return result

        voice.t3 = Mock()
        voice.t3.call.side_effect = call
        result = {
            "items": [
                item(
                    1,
                    "user_message",
                    f"Check the logs.\n\n{dictate.SPOKEN}"
                    if spoken
                    else "Check the logs.",
                ),
                item(2, "assistant_message", "I'll check the logs."),
                item(
                    5,
                    "assistant_message",
                    "The logs are clean.",
                    last_status,
                ),
            ],
            "hasMore": False,
            "thread": {"status": "completed"},
        }
        if wake_source:
            result["items"].insert(
                2,
                {
                    **item(
                        4, "user_message", 'Background command "Watch task" completed'
                    ),
                    "createdBy": "agent",
                    "creationSource": wake_source,
                },
            )
        with self.assertRaises(StopIteration):
            voice.read()
        return voice

    def test_reads_every_finished_message(self):
        voice = self.read()
        self.assertEqual(
            [c.args[0] for c in voice.speaker.say.call_args_list],
            ["I'll check the logs.", "The logs are clean."],
        )
        self.assertEqual(voice.after, 5)

    def test_background_command_inherits_spoken_input(self):
        for source in ("provider", "server"):
            with self.subTest(source=source):
                voice = self.read(wake_source=source)
                self.assertEqual(
                    [c.args[0] for c in voice.speaker.say.call_args_list],
                    ["I'll check the logs.", "The logs are clean."],
                )

    def test_background_command_inherits_typed_input(self):
        for source in ("provider", "server"):
            with self.subTest(source=source):
                self.read(
                    spoken=False, wake_source=source
                ).speaker.say.assert_not_called()

    def test_reads_a_message_before_its_turn_ends_but_not_while_it_streams(self):
        voice = self.read(last_status="running")
        voice.speaker.say.assert_called_once_with(
            "I'll check the logs.", reply=(1, "item-2")
        )
        self.assertEqual(voice.after, 2)  # the streaming one is read again

    def test_a_message_cut_off_is_not_read(self):
        voice = self.read(last_status="interrupted")
        voice.speaker.say.assert_called_once_with(
            "I'll check the logs.", reply=(1, "item-2")
        )
        self.assertEqual(voice.after, 5)

    def test_read_begun_before_a_newer_send_reads_nothing(self):
        voice = self.read(send=True)
        voice.speaker.say.assert_not_called()

    def test_old_reply_cannot_start_playing_after_source_change(self):
        voice = dictate.Voice.__new__(dictate.Voice)
        voice.lock = threading.Lock()
        voice.sent_event = Mock()
        voice.speaker = Mock()
        voice.thread, voice.sent = "thread", 1
        voice.reply = "Already heard."
        voice.change_source()
        voice.speak("thread", 1, {"itemId": "last", "text": "Late reply."})
        self.assertEqual(voice.reply, "")
        self.assertIsNone(voice.thread)
        voice.speaker.stop.assert_called_once()
        voice.speaker.say.assert_not_called()


class PhoneLinkTests(unittest.TestCase):
    def test_microphone_requires_its_own_request(self):
        with (
            tempfile.TemporaryDirectory() as runtime,
            patch.object(dictate, "voice", Mock()),
        ):
            marker, local = Path(runtime) / "phone", Path(runtime) / "local"
            with (
                patch.object(dictate.args, "phone_link", marker),
                patch.object(dictate.args, "local_dictation", local),
            ):
                self.assertIsNone(dictate.capture_source())
                marker.touch()
                self.assertIs(dictate.capture_source(), True)
                marker.unlink()
                self.assertIsNone(dictate.capture_source())
                local.mkdir()
                self.assertIs(dictate.capture_source(), False)
                marker.touch()
                self.assertIs(dictate.capture_source(), True)
                marker.unlink()
                self.assertIs(dictate.capture_source(), False)

    def test_phone_commit_resolves_the_current_top_level_thread_by_id(self):
        voice = dictate.Voice.__new__(dictate.Voice)
        voice.speaker = Mock()
        voice.send = Mock()
        voice.fresh = set()
        found = [
            {
                "threadId": "old",
                "environmentId": None,
                "title": "Coordinator",
                "updatedAt": "1",
            },
        ]
        voice.threads = Mock(return_value=found)
        utterance = dictate.Utterance()
        with (
            patch.object(dictate, "phone", True),
            patch.object(dictate, "voice", voice),
            patch.object(dictate, "sway_nodes", return_value=[]),
            patch.object(dictate, "clean", side_effect=lambda text: text),
            patch.object(dictate, "log"),
        ):
            utterance.add(np.zeros(dictate.FRAME), "Check the logs.", 0, 1)
            voice.threads.assert_not_called()
            found += [
                {
                    "threadId": "new",
                    "environmentId": "vps",
                    "title": "Coordinator",
                    "updatedAt": "2",
                },
                {
                    "threadId": "child",
                    "environmentId": "vps",
                    "parentThreadId": "new",
                    "updatedAt": "3",
                },
            ]
            utterance.commit()
        voice.send.assert_called_once_with(
            "Check the logs.\n\n" + dictate.SPOKEN,
            "Coordinator",
            ("vps", "new"),
            0,
            1,
        )


class UnheardReplyTests(unittest.TestCase):
    """A reply that waited while the user spoke on is dropped at their
    next message, which says so for the coordinator to take it up."""

    def send(self, thread, fresh=(), restart=False):
        voice = dictate.Voice.__new__(dictate.Voice)
        voice.speaker = Mock(drop_unheard=Mock(return_value=True))
        voice.t3 = Mock(call=Mock(return_value={"items": []}))
        voice.lock = threading.Lock()
        voice.thread, voice.fresh = ("vps", "followed"), set(fresh)
        voice.last = (thread, 0) if restart else None
        voice.running, voice.sent = restart, 0
        voice.sent_event = threading.Event()
        with patch.object(dictate, "phone", True), patch.object(dictate, "log"):
            voice.send("Go on.\n\n" + dictate.SPOKEN, thread=thread, start=1)
        sends = [c.args[1] for c in voice.t3.call.call_args_list]
        return voice.speaker.drop_unheard.called, sends[-1]["message"]

    def test_the_followed_thread_is_told(self):
        self.assertEqual(
            self.send(("vps", "followed")),
            (
                True,
                "Go on.\n\n" + dictate.UNHEARD + "\n\n" + dictate.SPOKEN,
            ),
        )

    def test_a_fresh_session_is_not_told(self):
        dropped, message = self.send(("vps", "followed"), [("vps", "followed")])
        self.assertTrue(dropped)
        self.assertEqual(message, "Go on.\n\n" + dictate.SPOKEN)

    def test_a_restart_is_not_told(self):
        dropped, message = self.send(("vps", "followed"), restart=True)
        self.assertTrue(dropped)
        self.assertEqual(message, "Go on.\n\n" + dictate.SPOKEN)

    def test_another_threads_reply_is_left_to_read(self):
        dropped, message = self.send(("vps", "other"))
        self.assertFalse(dropped)
        self.assertEqual(message, "Go on.\n\n" + dictate.SPOKEN)


class OtherThreadTests(unittest.TestCase):
    """A thread outside the coordinator project gets what is said, but its
    replies are not read aloud, and the coordinator thread followed still is."""

    def send(self, status, restart=True):
        voice = dictate.Voice.__new__(dictate.Voice)
        voice.speaker = Mock(drop_unheard=Mock(return_value=True))
        voice.t3 = Mock(call=Mock(return_value={}))
        voice.project = "coordinator"
        voice.find = Mock(return_value=(("vps", "task"), status))
        voice.lock = threading.Lock()
        voice.thread, voice.fresh = ("vps", "coordinator"), set()
        voice.last = (("vps", "task"), 0) if restart else None
        voice.running = voice.working = True
        voice.sent, voice.complained = 0, None
        voice.sent_event = threading.Event()
        with patch.object(dictate, "phone", False), patch.object(dictate, "log"):
            voice.send("Go on.\n\n" + dictate.SPOKEN, "nixfiles / Fix it", start=1)
        return voice

    def test_sent_with_spoken_and_not_followed(self):
        voice = self.send("completed")
        voice.find.assert_called_once_with("nixfiles / Fix it")
        ((tool, message),) = [c.args for c in voice.t3.call.call_args_list]
        self.assertEqual(tool, "t3_thread_send")
        self.assertEqual(
            message,
            {
                "threadId": "task",
                "environmentId": "vps",
                "message": "Go on.\n\n" + dictate.SPOKEN,
                "mode": "auto",
            },
        )
        # The coordinator thread followed is still read.
        self.assertEqual(voice.thread, ("vps", "coordinator"))
        self.assertEqual(voice.sent, 0)
        voice.speaker.stop.assert_not_called()
        voice.speaker.drop_unheard.assert_not_called()
        self.assertFalse(voice.sent_event.is_set())

    def test_a_running_turn_restarts(self):
        voice = self.send("running")
        self.assertEqual(voice.t3.call.call_args.args[1]["mode"], "restart")

    def test_a_refused_title_sends_nothing_and_warns(self):
        voice = dictate.Voice.__new__(dictate.Voice)
        voice.speaker = Mock()
        voice.t3 = Mock()
        voice.find = Mock(side_effect=dictate.T3Error("2 threads called 'x'"))
        voice.complained = None
        with (
            patch.object(dictate, "log"),
            patch.object(dictate, "notify_segment") as notify,
        ):
            voice.send("Go on.", "nixfiles / x")
        voice.t3.call.assert_not_called()
        voice.speaker.cue.assert_called_with(dictate.WARN_NOTES)
        notify.assert_called_once_with("Voice mode", "2 threads called 'x'")


class LinkedEnvironmentTests(unittest.TestCase):
    """A coordinator thread on a linked machine (the vps) shows in the same
    T3 window, but T3's tools find it only given that machine's id."""

    def voice(
        self, linked_status="reachable", linked_coordinator=False, other_workspace=None
    ):
        voice = dictate.Voice.__new__(dictate.Voice)
        voice.project = "coordinator"
        voice.linked_coordinator = linked_coordinator
        calls = []

        links = [
            {"environmentId": "vps", "label": "Renamed link", "status": linked_status}
        ]
        if other_workspace:
            links.append(
                {
                    "environmentId": "other-id",
                    "label": "Another link",
                    "status": "reachable",
                }
            )

        def call(tool, arguments):
            calls.append((tool, arguments))
            env = arguments.get("environmentId")
            if tool == "t3_environment_links":
                return {"links": links}
            if tool == "t3_project_list":
                return {
                    "projects": [
                        {
                            "id": f"{env}-project",
                            "title": "coordinator",
                            "workspaceRoot": "/etc/coordinator"
                            if env in (None, "vps")
                            else other_workspace,
                        },
                        {"id": f"{env}-other", "title": "nixfiles"},
                    ]
                }
            if tool == "t3_thread_list":
                if arguments["projectId"].endswith("-other"):
                    return {
                        "threads": [
                            {
                                "threadId": f"{env}-task",
                                "title": "Fix it",
                                "status": "running",
                            }
                        ]
                        if env == "vps"
                        else []
                    }
                title = "On the vps" if env else "Here"
                return {
                    "threads": [
                        {"threadId": f"{env}-thread", "title": title, "updatedAt": "1"}
                    ]
                }
            raise AssertionError(tool)

        voice.t3 = Mock()
        voice.t3.call.side_effect = call
        return voice, calls

    @staticmethod
    def renamed(voice, title, extra=()):
        """Make every thread found be called `title`, plus `extra` ones."""
        threads = voice.threads
        voice.threads = lambda *a, **k: (
            [{**t, "title": title} for t in threads(*a, **k)] + list(extra)
        )

    def test_finds_a_thread_on_the_vps(self):
        voice, calls = self.voice()
        with patch.object(dictate, "phone", False):
            self.assertEqual(
                voice.find("coordinator / On the vps"),
                (("vps", "vps-thread"), None),
            )
            self.assertEqual(
                voice.find("coordinator / Here"), ((None, "None-thread"), None)
            )
        self.assertIn(
            (
                "t3_thread_list",
                {
                    "environmentId": "vps",
                    "projectId": "vps-project",
                    "limit": 50,
                    "titleContains": "On the vps",
                },
            ),
            calls,
        )

    def test_finds_a_thread_of_any_project_not_read_aloud(self):
        voice, _ = self.voice()
        with patch.object(dictate, "phone", False):
            self.assertEqual(
                voice.find("nixfiles / Fix it"), (("vps", "vps-task"), "running")
            )
            with self.assertRaisesRegex(dictate.T3Error, "no T3 project called"):
                voice.find("elsewhere / Fix it")

    def test_skips_an_unreachable_machine(self):
        voice, calls = self.voice("unreachable")
        with (
            patch.object(dictate, "phone", False),
            self.assertRaisesRegex(dictate.T3Error, "no thread called"),
        ):
            voice.find("coordinator / On the vps")
        self.assertFalse(any(a.get("environmentId") for _, a in calls))

    def test_refuses_when_the_links_are_unknown(self):
        voice, _ = self.voice()
        call = voice.t3.call.side_effect

        def failing(tool, arguments):
            if tool == "t3_environment_links":
                raise dictate.T3Error("timed out")
            return call(tool, arguments)

        voice.t3.call.side_effect = failing
        with (
            patch.object(dictate, "phone", False),
            self.assertRaisesRegex(dictate.T3Error, "linked machines unknown"),
        ):
            voice.find("coordinator / Here")

    def test_reads_every_page_of_matching_titles(self):
        voice, calls = self.voice("unreachable")
        call = voice.t3.call.side_effect

        def paged(tool, arguments):
            if tool == "t3_thread_list" and "cursor" not in arguments:
                page = {"threadId": "new", "title": "Here 2"}
                return {"threads": [page], "nextCursor": 1}
            return call(tool, arguments)

        voice.t3.call.side_effect = paged
        with patch.object(dictate, "phone", False):
            self.assertEqual(
                voice.find("coordinator / Here"), ((None, "None-thread"), None)
            )
        self.assertEqual(
            [a.get("cursor") for t, a in calls if t == "t3_thread_list"], [1]
        )

    def test_vps_phone_ignores_stale_local_coordinator_project(self):
        voice, calls = self.voice(linked_coordinator=True)
        with patch.object(dictate, "phone", True):
            self.assertEqual(
                voice.phone_thread(), (("vps", "vps-thread"), "On the vps")
            )
        self.assertTrue(
            all(
                a.get("environmentId") == "vps"
                for tool, a in calls
                if tool != "t3_environment_links"
            )
        )

    def coordinators(self, here=(), vps=(), linked_coordinator=True, **kwargs):
        """A voice whose coordinator projects hold these threads: (id,
        title, settled), newest first."""
        voice, _ = self.voice(linked_coordinator=linked_coordinator, **kwargs)
        base_call = voice.t3.call.side_effect

        def call(tool, arguments):
            if tool != "t3_thread_list":
                return base_call(tool, arguments)
            env = arguments.get("environmentId")
            listed = {None: here, "vps": vps}[env]
            return {
                "threads": [
                    {
                        "threadId": id,
                        "title": title,
                        "settled": settled,
                        "updatedAt": str(len(listed) - i),
                    }
                    for i, (id, title, settled) in enumerate(listed)
                ]
            }

        voice.t3.call.side_effect = call
        return voice

    def test_a_settled_thread_does_not_make_its_title_ambiguous(self):
        old, new = ("old", "Coordinator", True), ("new", "Coordinator", False)
        for here, vps, found in (
            ([new], [old], (None, "new")),
            ([old], [new], ("vps", "new")),
            ([old, new], [], (None, "new")),
            ([], [old, new], ("vps", "new")),
        ):
            with self.subTest(here=here, vps=vps):
                voice = self.coordinators(here, vps)
                self.assertEqual(voice.find("coordinator / Coordinator")[0], found)

    def test_only_settled_threads_are_still_talked_to(self):
        old = ("old", "Coordinator", True)
        for here, vps, found in (
            ([old], [], (None, "old")),
            ([], [old], ("vps", "old")),
        ):
            with self.subTest(here=here, vps=vps):
                voice = self.coordinators(here, vps)
                self.assertEqual(voice.find("coordinator / Coordinator")[0], found)
        voice = self.coordinators([old], [old])
        with self.assertRaisesRegex(dictate.T3Error, "2 threads called"):
            voice.find("coordinator / Coordinator")

    def test_two_unsettled_threads_are_refused_naming_their_machines(self):
        a, b = ("a", "Coordinator", False), ("b", "Coordinator", False)
        for here, vps, where in (
            ([a], [b], "on this machine and Renamed link"),
            ([a, b], [("c", "Coordinator", True)], "on this machine"),
            ([], [a, b], "on Renamed link"),
        ):
            with self.subTest(here=here, vps=vps):
                voice = self.coordinators(here, vps)
                with self.assertRaisesRegex(
                    dictate.T3Error,
                    f"^2 threads called 'Coordinator' in coordinator, {where}: rename one$",
                ):
                    voice.find("coordinator / Coordinator")

    def test_desktop_talks_to_the_coordinator_on_either_machine(self):
        for linked_coordinator in (True, False):
            with self.subTest(linked_coordinator=linked_coordinator):
                voice = self.coordinators(
                    [("a", "Here", False)],
                    [("b", "There", False)],
                    linked_coordinator,
                )
                self.assertEqual(voice.find("coordinator / Here")[0], (None, "a"))
                self.assertEqual(voice.find("coordinator / There")[0], ("vps", "b"))

    def test_a_local_coordinator_is_followed_to_be_read_aloud(self):
        voice = self.coordinators([("a", "Here", False)])
        base_call = voice.t3.call.side_effect
        sent = []

        def call(tool, arguments):
            if tool == "t3_thread_read":
                return {"items": [{"position": 7}]}
            if tool == "t3_thread_send":
                sent.append(arguments)
                return {}
            return base_call(tool, arguments)

        voice.t3.call.side_effect = call
        voice.speaker = Mock()
        voice.lock = threading.Lock()
        voice.sent_event = threading.Event()
        voice.fresh, voice.sent = set(), 0
        voice.thread = voice.last = voice.complained = None
        with patch.object(dictate, "phone", False), patch.object(dictate, "log"):
            voice.send("Hello.", "coordinator / Here")
        self.assertEqual([m["threadId"] for m in sent], ["a"])
        self.assertNotIn("environmentId", sent[0])
        self.assertEqual((voice.thread, voice.after), ((None, "a"), 7))

    def test_phone_prefers_an_unsettled_thread_to_one_settled_later(self):
        old, new = ("old", "Old", True), ("new", "New", False)
        voice = self.coordinators([("a", "Here", False)], [old, new])
        with patch.object(dictate, "phone", True):
            self.assertEqual(voice.phone_thread(), (("vps", "new"), "New"))
        voice = self.coordinators([("a", "Here", False)], [old])
        with patch.object(dictate, "phone", True):
            self.assertEqual(voice.phone_thread(), (("vps", "old"), "Old"))

    def test_linked_voice_refuses_two_active_projects_with_the_coordinator_workspace(
        self,
    ):
        voice, _ = self.voice(
            linked_coordinator=True, other_workspace="/etc/coordinator"
        )
        with self.assertRaisesRegex(dictate.T3Error, "multiple linked T3 coordinator"):
            voice.threads(complete=True)

    def test_linked_voice_reports_missing_coordinator_without_local_fallback(self):
        voice, calls = self.voice("unreachable", linked_coordinator=True)
        with self.assertRaisesRegex(dictate.T3Error, "no reachable T3 coordinator"):
            voice.threads(complete=True)
        self.assertEqual(calls, [("t3_environment_links", {})])

    def test_refuses_a_title_two_threads_on_one_machine_have(self):
        voice, _ = self.voice()
        with patch.object(dictate, "phone", False):
            self.renamed(
                voice,
                "On the vps",
                [
                    {
                        "environmentId": "vps",
                        "threadId": "older",
                        "title": "On the vps",
                        "updatedAt": "0",
                        "machine": "vps",
                    }
                ],
            )
            with self.assertRaisesRegex(
                dictate.T3Error, "3 threads called 'On the vps' in coordinator"
            ):
                voice.find("coordinator / On the vps")
        voice, _ = self.voice("unreachable")
        with patch.object(dictate, "phone", False):
            self.renamed(
                voice,
                "Here",
                [
                    {
                        "environmentId": None,
                        "threadId": "older",
                        "title": "Here",
                        "machine": "this machine",
                    }
                ],
            )
            with self.assertRaisesRegex(
                dictate.T3Error, "2 threads called 'Here' in coordinator"
            ):
                voice.find("coordinator / Here")

    def test_vps_desktop_checks_other_linked_hosts_for_title_collisions(self):
        voice, _ = self.voice(
            linked_coordinator=True, other_workspace="/tmp/coordinator"
        )
        base_call = voice.t3.call.side_effect
        second_title = "On the vps"
        second_host_fails = False

        def call(tool, arguments):
            if (
                tool == "t3_thread_list"
                and arguments.get("environmentId") == "other-id"
                and arguments["projectId"] == "other-id-project"
            ):
                if second_host_fails:
                    raise dictate.T3Error("timed out")
                return {
                    "threads": [
                        {
                            "threadId": "other-thread",
                            "title": second_title,
                            "updatedAt": "1",
                        }
                    ]
                }
            return base_call(tool, arguments)

        voice.t3.call.side_effect = call
        with patch.object(dictate, "phone", False):
            with self.assertRaisesRegex(dictate.T3Error, "2 threads called"):
                voice.find("coordinator / On the vps")
            second_title = "Another coordinator"
            self.assertEqual(
                voice.find("coordinator / Another coordinator"),
                (("other-id", "other-thread"), None),
            )
            # A machine that doesn't answer could hold the thread on screen.
            second_host_fails = True
            with self.assertRaisesRegex(dictate.T3Error, "other-id did not answer"):
                voice.find("coordinator / On the vps")

    def test_phone_refuses_a_partial_lookup(self):
        voice, _ = self.voice()
        call = voice.t3.call.side_effect

        def failing(tool, arguments):
            if tool == "t3_thread_list" and arguments.get("environmentId"):
                raise dictate.T3Error("timed out")
            return call(tool, arguments)

        voice.t3.call.side_effect = failing
        voice.speaker = Mock()
        with (
            patch.object(dictate, "phone", True),
            patch.object(dictate, "notify_segment"),
            patch.object(dictate, "log"),
        ):
            voice.complained = None
            self.assertIsNone(voice.phone_thread())
            self.assertIn("did not answer", voice.complained)
            with self.assertRaisesRegex(dictate.T3Error, "vps did not answer"):
                voice.find("coordinator / Here")

    def test_target_is_a_thread_of_any_project_the_focused_first(self):
        voice = dictate.Voice.__new__(dictate.Voice)
        voice.project = "coordinator"
        nodes = [
            {"app_id": dictate.T3_APP_ID, "name": "coordinator / Plans"},
            {"app_id": "foot", "name": "nixfiles / not T3", "focused": True},
            {"app_id": dictate.T3_APP_ID, "name": "T3 Code"},
        ]
        self.assertEqual(voice.target(nodes), "coordinator / Plans")
        nodes.append(
            {"app_id": dictate.T3_APP_ID, "name": "nixfiles / Fix it", "focused": True}
        )
        self.assertEqual(voice.target(nodes), "nixfiles / Fix it")
        with patch.object(dictate, "phone", False):
            self.assertTrue(voice.reads("coordinator / Plans"))
            self.assertFalse(voice.reads("nixfiles / Fix it"))

    def test_locates_a_thread_by_its_environment(self):
        self.assertEqual(dictate.at((None, "t")), {"threadId": "t"})
        self.assertEqual(
            dictate.at(("vps", "t")), {"threadId": "t", "environmentId": "vps"}
        )


class SayableTests(unittest.TestCase):
    """What the voice is given: sherpa-onnx drops each word its lexicon lacks."""

    known = set(
        "i opened the and it gets user's p r p's r's k s v each one says done "
        "mostly or it's fine repos one two three four five six seven zero "
        "seventy twenty percent on at oh fourteen point".split()
    )

    def test_known_words_pass(self):
        text = "I opened the PR and it gets the user's"
        self.assertEqual(
            dictate.sayable(text, self.known),
            ("I opened the P R and it gets the user's", []),
        )

    def test_quotes_brackets_and_dashes_are_taken_off_words(self):
        said, unknown = dictate.sayable(
            "It says “done” (mostly) — and/or it’s fine.", self.known
        )
        self.assertEqual(said, "It says done mostly, and or it's fine.")
        self.assertEqual(unknown, [])

    def test_numbers_dates_and_times_become_words(self):
        said, _ = dictate.sayable(
            "2 PRs, 75% on 2026-12-27 at 14:05, v2.0.4", self.known
        )
        self.assertEqual(
            said,
            "two P R's, seventy five percent on December twenty seventh, "
            "twenty twenty six at fourteen oh five, v two point zero point four",
        )

    def test_numbers_keep_their_digits(self):
        for text, said in (
            ("3.10", "three point one zero"),
            ("1,234", "one thousand, two hundred and thirty four"),
            ("1,2,3", "one, two, three"),
            ("1–2", "one to two"),
            ("25:99", "twenty five: ninety nine"),
            ("-5 and −5", "minus five and minus five"),
            ("1-2", "one two"),
            ("a .5 cut", "a point five cut"),
        ):
            self.assertEqual(dictate.sayable(text, set())[0], said, text)

    def test_acronyms_and_mixed_words_are_spelled(self):
        said, unknown = dictate.sayable("PRs and PR's and k3s", self.known)
        self.assertEqual(said, "P R's and P R's and k three s")
        self.assertEqual(unknown, [])

    def test_possessive_said_as_plural(self):
        self.assertEqual(dictate.sayable("the repo's", self.known), ("the repos", []))

    def test_unknown_words_are_reported(self):
        self.assertEqual(
            dictate.sayable("each one nixes it", self.known),
            ("each one nixes it", ["nixes"]),
        )


if __name__ == "__main__":
    unittest.main()
