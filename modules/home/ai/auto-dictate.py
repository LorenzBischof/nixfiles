"""Always-on English dictation: type what the user says in English, drop the rest.

Microphone -> loudness gate -> Silero VAD -> Smart Turn segments -> (worker)
the user's voice? -> Parakeet, close by? -> English? -> voxtype-text -> wtype.

A segment ends where Smart Turn, asked after TURN_CHECK of silence, says the
speaker is done (from intonation and pace, not the pause), else after
UNFINISHED, and is transcribed and typed at once. What commits it (Enter, a
voice message) waits COMMIT_SILENCE more; speech sooner puts it off, and
continues the utterance. The log says which ended a segment
("turn 0.91", "unfinished, turn 0.10"), the gap since the last segment, and
in a "held:" line the pauses Smart Turn waited through.

A segment is typed only if
- it is the user's voice (TitaNet, cosine to the mean of the --profile
  segments) close to the microphone (Brouhaha's C50). Other people's Swiss
  German comes out of Parakeet as fluent English, and they reach the
  microphone louder than the user dictates, so neither text nor loudness
  tells them apart. Another voice is skipped before Parakeet hears it,
  unless the live check matched it. With the bar's "voiceProfile" off only
  C50 decides;
- Parakeet is sure of it (MIN_TOP, MIN_THIRD), from the per-word confidence
  our patch to voxtype's worker sends;
- it is English: every word in WORDS, or more than SHORT_WORDS and langid
  says so (langid weighs letters, which takes many words);
- no other app records the microphone (a call, voxtype's own dictation).
A lone word other than LONE_WORDS is held and judged with what follows, as
is a segment Smart Turn said is unfinished that can't be typed alone yet,
unless it is clearly not English (MAX_ENGLISH): held, the user's German
would be transcribed again with each segment that follows it.

Only typed text, the user's English, is logged as it is, for
dictation-replacements; any other as digest(). A live segment not typed gets
a notification saying why. The first live probe match with the voice profile
shows a silent notification while the segment is still open.

A segment that follows a typed one within CONTINUE, into the same window with
no key pressed in between (--keypresses), continues its utterance: the audio
not yet final is transcribed again and the screen corrected, backspacing only
from where the two differ. Words two passes agree on up to a sentence end are
final and their audio is dropped. Cleanup (voxtype-text with voxtype's config:
fillers, replacements, "scratch that") runs on the whole utterance after it is
judged. A closing "send it" presses Enter at once; while the bar's
"autoSubmit" is on, the commit presses it.

Parakeet runs in voxtype's GGUF worker, loaded once: `voxtype transcribe`
would load the model for every segment. A worker thread transcribes while
capture carries on.

--segments keeps each segment's audio and a JSON note, for labelling, while
the bar's "keepSegments" is on; files older than KEEP_DAYS are deleted.

--coordinator-project talks to that T3 project's threads rather than
dictating into them: see Voice. With --file, --coordinator-thread names the
thread and --dry-run logs what would be read aloud.

The bar's switches (SWITCHES) are read from --settings each time one is used.
It runs as a Type=notify user unit whose status, shown in the bar, is
"listening", "recording" or "speaking". Unplugging the charger stops it.

Usage: auto-dictate VAD_ONNX TURN_ONNX SPEAKER_ONNX ECHO_ONNX GGUF_WORKER
                    MODEL WORDS VOXTYPE_TEXT VOXTYPE_CONFIG [--file WAV]
                    [--dry-run] [--keypresses FILE] [--segments DIR]
                    [--profile DIR] [--coordinator-project NAME
                    --tts DIR --t3-token FILE] [--coordinator-thread ID]
                    [--settings FILE]

SPEAKER_ONNX is TitaNet-small as sherpa-onnx exports it, ECHO_ONNX Brouhaha
exported by brouhaha-export.py. MODEL is a file name in voxtype's model
directory, WORDS an English word list, one word per line.
"""

import argparse
import collections
import concurrent.futures
import fcntl
import hashlib
import json
import math
import os
import queue
import re
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import typing
import urllib.error
import urllib.request
import uuid
import wave
from pathlib import Path

import langid.langid
import numpy as np
import onnxruntime as ort
import sherpa_onnx

RATE = 16000
FRAME = 512  # 32 ms, the only size Silero takes at 16 kHz
CONTEXT = 64  # samples of the previous frame Silero expects in front


def frames(seconds):
    return int(seconds * RATE / FRAME)


START = 0.5  # speech probability that opens a segment
STOP = 0.35  # below this a frame counts as silence
TURN_CHECK = frames(0.2)  # silence after which Smart Turn is asked, as Pipecat does
TURN_SECONDS = 8  # the audio Smart Turn takes, the turn's last 8 s
TURN_DONE = 0.5  # Smart Turn's probability that ends the segment, at once...
# ...else this much silence does: the speaker isn't done.
UNFINISHED = frames(1.5)
# A commit (Enter, a voice message) waits this much silence after its segment
# ended, which is 2.2 s after a finished turn and 3.5 s after an unfinished
# one. Committing at once cut turns short that went on right after, as LiveKit's
# 0.5 s minimum avoids; speech within it puts the commit off and continues the
# utterance instead, and the pass over both corrects the screen. 1.2 s after a
# finished turn left too little room to pause between sentences; an
# unfinished one committed after 0.5 s cut "Could we -" and "Like" off, and
# 1.5 s still felt rushed.
COMMIT_SILENCE = frames(2)
MIN_SPEECH = frames(0.4)  # shorter segments are noise...
# ...except one begun within a commit's hold: a word said after a pause that
# short ("…, too") was part of the segment before while segments ended later.
MIN_JOINED_SPEECH = frames(0.15)
MAX_SEGMENT = frames(30)
PREROLL = frames(0.5)  # audio kept from before the VAD fired
GATE = 10  # dB over the noise floor that wakes the VAD

# A message to the thread the last went to, whose speech started within this
# of the last's end, restarts the turn the last started rather than steering
# it: a turn ended too early, so the agent answers both together, before it
# has done much. Later, what it has done is kept and the message steers.
RESTART = frames(5)

CONTINUE = frames(3)  # a gap up to this after a typed segment continues it...
CONTINUE_WATCHED = frames(10)  # ...or this, when keypresses tell typing apart
MAX_UTTERANCE = frames(30)  # this much audio not yet final starts a new one
SAME_TIME = 240  # ms two passes may place the same word apart, 3 encoder frames
SENTENCE_END = (".", "?", "!")

IDLE_POLL = 0.5  # seconds between reads while idle...
ACTIVE_POLL = 0.05  # ...while a segment is open

# The 25 Parakeet writes: with fewer, its other output is forced onto one of
# them (Norwegian-looking text came out English at 0.999 among en/de/fr/it).
LANGUAGES = (
    "bg cs da de el en es et fi fr hr hu it lt lv mt nl pl pt ro ru sk sl sv uk".split()
)
MIN_CONFIDENCE = 0.8
# Unfinished text langid gives less than this chance of being English is
# dropped, not held for what follows, whichever language it guesses: Swiss
# German often comes out as Swedish, Dutch or Danish. Measured 2026-12-12:
# none of the user's 180 typed English segments of more than SHORT_WORDS
# with an unlisted word came under 0.2; it drops 294 of 350 Swiss German
# segments of more than SHORT_WORDS, where one language at 0.99 dropped 281.
MAX_ENGLISH = 0.01
MIN_WORDS = 2  # a single word is too easily misheard as English...
# ...except these, replies to an agent's question. Parakeet's confidence can't
# stand in for the list: it is as sure of a lone foreign word as of English.
LONE_WORDS = {"yes", "no", "okay", "ok", "continue"}
# "Send it" closing a sentence or clause, and not itself a question.
SEND = re.compile(r"(?:^|(?<=[.!?,;]))\s*send it[.!]?\s*$", re.IGNORECASE)
# Said alone in a coordinator thread: sends nothing, and the next message
# starts a fresh session, as T3's /clear (which its API never sees) does.
CLEAR = re.compile(
    r"^\s*(?:/clear|slash clear|clear (?:the )?context)[.!]?\s*$", re.IGNORECASE
)
# Parakeet's confidence in each word (its least sure token) tells what it
# heard from what it guessed. A guess is fluent but sure of nothing ("Fine to
# the lamp it." at 0.92 to 0.97), or has one unsure word a mean would hide.
# So a segment needs a word of MIN_TOP and its least sure third at MIN_THIRD;
# a third, not the minimum, so one misheard name in a long sentence passes.
# Commands (SEND, CLEAR, playback) skip both: said alone, Parakeet is less
# sure of them. Measured on the journal 2026-12-03..08 with little margin
# either way (the log rounds to two places): re-measure on the journal.
# MIN_TOP was 0.955 until 2026-12-11.
MIN_TOP = 0.94
MIN_THIRD = 0.865
SHORT_WORDS = 3  # up to this many, every word has to be in the word list
WORD = re.compile(r"[^\W\d_]+(?:'[^\W\d_]+)?")  # letters, with "don't" as one word

# The user's voice, close by. On one evening (2026-12-08) of the user's
# English and others' Swiss German in the same room, voice 0.5 passed every
# real word of the user's and 4% of the others', none of which the text rules
# typed; short segments have the least margin. C50 put the user at 13 dB and
# up, others around 5; on 2026-12-10 the user's own messages also came in at
# 10 and 11 and were dropped, hence 9, and at voice 0.36 and 0.38, hence 0.35
# (others' that day: 0.10 and 0.14). Re-measure on other days, distances and
# voices.
PROFILE_SECONDS = 3  # the user's segments this long or more make the profile
PROFILE_CACHE = (
    Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
    / "auto-dictate/profile.npz"
)
MIN_VOICE = 0.35  # cosine to the profile
MIN_C50 = 9  # dB
ECHO_SECONDS = 6  # Brouhaha's training window; shorter audio is tiled up to it
# Threads for each, run at once while Parakeet transcribes on the GPU: 4 was
# fastest on battery (2026-12-09), the echo of a 1.3 s segment in 21 ms.
CHECK_THREADS = 4

# Live voice check while a segment is open. Measured leave-one-out on 196
# labelled user segments (2026-12-11), keeping PREROLL in front to preserve the
# onset of the first syllable: at 0.4 s after VAD onset 95.9% already pass
# MIN_VOICE (vs 68.4% without preroll), 99.5% by 1.0 s, and 100% (164/164,
# min 0.48) by 2.0 s. TitaNet runs before Brouhaha because it is 2.6x-16x
# cheaper on short audio (Brouhaha always tiles to ECHO_SECONDS = 6 s), so
# other voices short-circuit without running Brouhaha at all. When only C50
# runs (voiceProfile off or no profile), wait until LIVE_ECHO_SPEECH (~1.15 s
# voiced, >= 1.65 s with preroll): tiling 0.9 s into 6 s inflated simulated
# far-field C50 past 9 dB in 45% of clips, dropping to 0% by 1.5 s total.
LIVE_CHECK_SPEECH = frames(0.4)
LIVE_ECHO_SPEECH = 3 * LIVE_CHECK_SPEECH  # ~1.15 s voiced (~1.65 s with preroll)
LIVE_DECIDE_SPEECH = 6 * LIVE_CHECK_SPEECH  # ~2.30 s voiced (~2.80 s with preroll)

KEEP_DAYS = 14  # kept segments older than this are deleted

# Voice mode, see Voice.
T3_URL = "http://127.0.0.1:3773/mcp"
T3_APP_ID = "com.t3tools.T3Code"
# Kokoro v1.0's speaker that reads replies: 3 is af_heart.
VOICE_ID = 3
DUCK_GAIN = 0.8  # about 2 dB down while the live voice check is pending
DUCK_TRIES = 4  # gain lookups or writes before the ducking gives up on a reply
POLL_RUNNING = 0.3  # seconds between reads of the thread while it works...
POLL_IDLE = 2.0  # ...and otherwise, for what a finished background task adds
# While the agent runs a turn and nothing is read aloud, a soft hum says it
# is on it: WORKING_HZ and its octave at a third, swelling between 30% and
# 100% of WORKING_LEVEL every WORKING_SWELL seconds. Chosen by ear 2026-12-10.
WORKING_HZ = 220
WORKING_SWELL = 2.0  # whole cycles of both tones, so the loop is seamless
WORKING_LEVEL = 0.07
WORKING_DELAY = 0.5  # silence first, so the hum never lands on the sent chime
WORKING_FADE = 0.3  # in at the start; out over one piece, 0.1 s, at the end
# The sent chime falling: a message failed to send, or in a coordinator
# thread the user's speech, close by, was skipped (unsure, too short, not
# English). Speech skipped as another voice or far off gets nothing: mostly
# others and the room.
WARN_NOTES = (880, 587)
# "Clear context": three notes falling, the last lower than any other cue's.
CLEAR_NOTES = (784, 587, 392)
HEARD_WORDS = 12  # words of a cut-off reply quoted in the next message
# The last line of every message voice mode sends. It tells the coordinator
# a message was spoken rather than typed, which T3's own note doesn't: that
# says only that it came through T3's tools, as messages other threads send
# do too. Only replies to a message with it are read aloud.
SPOKEN = "[spoken]"
# A segment that cut the reading off but turns out not to be the user
# speaking to it (another voice, noise, or only this) lets the reading go on
# from the sentence it cut, as LiveKit resumes a false interruption.
BACKCHANNEL = re.compile(
    r"^\s*(?:m+-?h+m*|h+m+|mm+|uh-huh|yeah|yep|right|okay|ok|sure|got it|i see|ah|oh)[.!,]?\s*$",
    re.IGNORECASE,
)
HELD_MAX = 40  # seconds a cut-off reading waits to be resumed before it is dropped
# Said alone in a coordinator thread, these act on the reading rather than
# being sent: stop it, read the last reply again, or read slower or faster.
STOP_READING = re.compile(
    r"^\s*(?:stop|quiet|be quiet|shush|stop (?:talking|reading))[.!]?\s*$",
    re.IGNORECASE,
)
REPEAT = re.compile(
    r"^\s*(?:repeat(?: that| it)?|say (?:that|it) again|come again|what did you say)[.!?]?\s*$",
    re.IGNORECASE,
)
SLOWER = re.compile(
    r"^\s*(?:slower|slow down|(?:speak|talk|read) (?:more )?slow(?:er|ly))[.!]?\s*$",
    re.IGNORECASE,
)
FASTER = re.compile(
    r"^\s*(?:faster|speed up|(?:speak|talk|read) faster)[.!]?\s*$", re.IGNORECASE
)
PLAYBACK = (STOP_READING, REPEAT, SLOWER, FASTER)
PACE_STEP = 1.15  # how much one "slower" or "faster" changes the pace...
PACE_RANGE = (0.6, 1.8)  # ...within this
PACE_FILE = (
    Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
    / "auto-dictate/pace"
)
# Silence played first to a Bluetooth sink, which wakes from suspend only
# once audio comes and so lost a reply's first words (2026-12-10).
BLUETOOTH_LEAD = 0.5

NODE_NAME = "auto-dictate"

p = argparse.ArgumentParser()
p.add_argument("vad")
p.add_argument("turn")
p.add_argument("speaker")
p.add_argument("echo")
p.add_argument("worker")
p.add_argument("model")
p.add_argument("words")
p.add_argument("voxtype_text")
p.add_argument("voxtype_config")
p.add_argument("--file", help="read a 16 kHz mono WAV instead of the microphone")
p.add_argument("--dry-run", action="store_true", help="log instead of typing")
p.add_argument("--keypresses", help="token that changes when a key is pressed")
p.add_argument("--segments", help="directory to keep each segment's audio in")
p.add_argument("--profile", help="directory of the user's segments, for their voice")
p.add_argument("--coordinator-project", help="T3 project whose threads are talked to")
p.add_argument("--tts", help="directory of the Kokoro model that reads replies")
p.add_argument("--t3-token", help="file t3-voice-login saved the T3 login in")
p.add_argument(
    "--coordinator-thread", help="with --file: T3 thread to send each segment to"
)
p.add_argument("--settings", help="JSON file of the bar's switches")
args = p.parse_args()
if args.keypresses:
    CONTINUE = CONTINUE_WATCHED


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def digest(text):
    """What the log says in place of a text: a hash, to find a known text by."""
    return "#" + hashlib.sha256(text.strip().encode()).hexdigest()[:12]


# The bar's settings and what each is when the file doesn't say.
SWITCHES = {
    "autoSend": True,
    "autoSubmit": False,
    "readAloud": True,
    "soundCues": True,
    "voiceProfile": True,
    "keepSegments": False,
    "segmentDescription": "",
}


class Settings:
    """The bar's switches, from --settings: read again only when the file
    changes, so asking on every sentence costs a stat."""

    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.mtime = None
        self.values = {}

    def __getitem__(self, key):
        """The setting's value; anything unreadable leaves its default."""
        default = SWITCHES[key]
        if not self.path:
            return default
        with self.lock:
            try:
                mtime = os.stat(self.path).st_mtime_ns
                if mtime != self.mtime:
                    self.mtime = mtime  # a bad file is told of once, not per read
                    with open(self.path) as f:
                        values = json.load(f)
                    self.values = values if isinstance(values, dict) else {}
                    log(f"settings: {self.values}")
            except FileNotFoundError:
                self.mtime, self.values = None, {}
            except (OSError, ValueError) as e:
                log(f"settings unreadable, keeping the last: {e}")
            value = self.values.get(key, default)
        return value if type(value) is type(default) else default


settings = Settings(args.settings)
state = None
recording = speaking = False
# The frame on the segment clock the next commit is due at, if one waits:
# set by the capture loop, which queues COMMIT then.
commit_at = None
# Commits queued and not done yet; with commit_at, what replies wait on.
commits_queued = 0
commits_lock = threading.Lock()
status_lock = threading.Lock()


def notify(message):
    """Tell systemd, when it runs this as a Type=notify unit."""
    path = os.environ.get("NOTIFY_SOCKET")
    if not path:
        return
    if path.startswith("@"):  # an abstract socket
        path = "\0" + path[1:]
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
        s.connect(path)
        s.sendall(message.encode())


def emit(new=None):
    """Report the state as the unit's status; the first one also means ready.
    The capture loop says "listening" or "recording"; while a reply is read
    aloud, the status says "speaking" unless it is recording."""
    global state, recording
    with status_lock:
        if new is not None:
            recording = new == "recording"
        current = "recording" if recording else "speaking" if speaking else "listening"
        if current != state:
            state = current
            notify(f"READY=1\nSTATUS={state}")


def set_speaking(on):
    global speaking
    with status_lock:
        speaking = on
    if state is not None:  # not before the microphone is open
        emit()


class VoiceProbe:
    """Check whether an open segment sounds like the user speaking nearby.

    Check a growing prefix with preroll until a match or the voiced-audio
    deadline. In voice mode, lower the reply's volume while checking and hold
    that reply on a profile match. The full segment still decides dictation.
    """

    def __init__(self, speaker=None):
        self.speaker = speaker
        self.listener = None
        self.lock = threading.Lock()
        self.event = threading.Event()
        self.generation = 0
        self.frames = None  # list of frames while checking, None when idle/decided
        self.matched = None  # the generation that matched, see matched_now()
        self.voiced = 0
        self.next_check = LIVE_CHECK_SPEECH
        self.playback = self.barged = None
        threading.Thread(target=self.run, daemon=True).start()

    def attach(self, listener):
        with self.lock:
            self.listener = listener
            if self.frames is not None and self.voiced >= self.next_check:
                self.event.set()

    def start(self, initial_frames):
        with self.lock:
            self.generation += 1
            self.playback = self.speaker.current_playback() if self.speaker else None
            self.barged = None
            self.frames = list(initial_frames)
            self.voiced = 1
            self.next_check = LIVE_CHECK_SPEECH
            if self.playback is not None and self.profile_enabled():
                self.speaker.duck(self.playback)

    def push(self, frame, is_voiced):
        with self.lock:
            if self.frames is None:
                return
            self.frames.append(frame)
            if is_voiced:
                self.voiced += 1
            if self.listener is not None and self.voiced >= self.next_check:
                self.event.set()

    def matched_now(self):
        """Whether the open segment matched live."""
        with self.lock:
            return self.matched == self.generation

    def stop(self):
        with self.lock:
            self.finish_live()
            self.voiced = 0
            self.next_check = LIVE_CHECK_SPEECH
            return self.generation, self.barged

    def finish_live(self):
        """Stop checking and restore the volume, with the probe lock held."""
        self.frames = None
        if self.playback is not None:
            self.speaker.duck(self.playback, enabled=False)

    def profile_enabled(self):
        return (
            self.listener is not None
            and self.listener.profile is not None
            and settings["voiceProfile"]
        )

    def confirm(self, generation, similar, c50):
        """Use completed speech if the live check did not hold the reply."""
        if (
            similar is None
            or not math.isfinite(similar)
            or not (similar >= MIN_VOICE and c50 >= MIN_C50)
        ):
            return None
        with self.lock:
            if self.holdable(generation):
                self.barged = self.speaker.hold(self.playback)
                return self.barged
        return None

    def can_hold(self, generation):
        """Whether confirm() could still hold the reply for this check."""
        with self.lock:
            return self.holdable(generation)

    def holdable(self, generation):
        return (
            generation == self.generation
            and self.frames is None
            and self.barged is None
            and self.playback is not None
            and self.profile_enabled()
        )

    def check_once(self):
        """Run one pending live check if eligible."""
        with self.lock:
            if (
                self.frames is None
                or self.listener is None
                or self.voiced < self.next_check
            ):
                return False
            listener = self.listener
            use_profile = self.profile_enabled()
            if not use_profile and self.voiced < LIVE_ECHO_SPEECH:
                self.next_check = LIVE_ECHO_SPEECH
                return False
            gen = self.generation
            voiced_count = self.voiced
            self.next_check = (
                sys.maxsize
                if voiced_count >= LIVE_DECIDE_SPEECH
                else min(voiced_count + LIVE_CHECK_SPEECH, LIVE_DECIDE_SPEECH)
            )
            frames_so_far = self.frames.copy()
        try:
            matched, summary = listener.check(
                np.concatenate(frames_so_far), use_profile
            )
        except Exception as e:
            log(f"  live voice check failed: {e}")
            with self.lock:
                if gen == self.generation:
                    self.finish_live()
            return False
        speech_s = voiced_count * FRAME / RATE
        with self.lock:
            if self.frames is None or gen != self.generation:
                return True
            profile_match = matched and use_profile and self.profile_enabled()
            if matched and (not use_profile or profile_match):
                if profile_match:
                    self.matched = gen
                    if self.playback is not None:
                        self.barged = self.speaker.hold(self.playback)
                self.finish_live()
                log(f"  live voice: matched at {speech_s:.2f}s ({summary})")
            elif voiced_count >= LIVE_DECIDE_SPEECH:
                self.finish_live()
                log(f"  live voice: no match at {speech_s:.2f}s ({summary})")
        if profile_match:
            threading.Thread(
                target=notify_segment,
                args=("Voice matched your profile",),
                kwargs={"silent": True},
                daemon=True,
            ).start()
        return True

    def run(self):
        while True:
            self.event.wait()
            self.event.clear()
            while self.check_once():
                pass


def on_mains():
    """Whether a mains supply is online; a machine without one counts as yes."""
    supplies = [
        s
        for s in Path("/sys/class/power_supply").glob("*")
        if (s / "type").read_text().strip() == "Mains"
    ]
    return not supplies or any(
        (s / "online").read_text().strip() == "1" for s in supplies
    )


def pw_dump():
    """PipeWire's objects, or none if it can't be asked."""
    try:
        out = subprocess.run(
            ["pw-dump"], capture_output=True, text=True, timeout=5
        ).stdout
        return json.loads(out)
    except (OSError, ValueError, subprocess.SubprocessError):
        return []


class PipeWire:
    """pw_dump() as of the last speech onset. It is asked for then, on a
    thread of its own, so judging the segment doesn't wait for it: a call
    starting while one segment is spoken changes nothing."""

    def __init__(self):
        self.pool = concurrent.futures.ThreadPoolExecutor(1)
        self.future = None

    def refresh(self):
        # One at a time: onsets while one runs share its answer, rather
        # than queue up behind a pw-dump that hangs.
        if self.future is None or self.future.done():
            self.future = self.pool.submit(pw_dump)

    def objects(self):
        future = self.future
        return pw_dump() if future is None else future.result()


pipewire = PipeWire()


def other_recorder():
    """Name of another app recording from a microphone, if one is: a call,
    or voxtype's own dictation."""
    for o in pipewire.objects():
        node = (o.get("info") or {}).get("props") or {}
        if node.get("media.class") != "Stream/Input/Audio":
            continue
        if node.get("node.name") == NODE_NAME:
            continue
        # A filter's capture half (echo-cancel, a filter-chain) records only
        # for whoever reads its source, auto-dictate included.
        if node.get("node.link-group"):
            continue
        return node.get("application.name") or node.get("node.name") or "another app"
    return None


def microphone():
    """The microphone auto-dictate hears, behind any filter (echo-cancel, the
    Bluetooth bridge), as its device and port, and its gain in dB."""
    info = {o["id"]: o.get("info") or {} for o in pipewire.objects()}
    props = {i: o.get("props") or {} for i, o in info.items()}
    # Links: each node to the node feeding it.
    feeds = {
        i["input-node-id"]: i.get("output-node-id")
        for i in info.values()
        if "input-node-id" in i
    }
    # Filters: the capture half of each, by link group.
    groups = {
        p["node.link-group"]: i
        for i, p in props.items()
        if "node.link-group" in p
        and str(p.get("media.class")).startswith("Stream/Input")
    }
    node = next((i for i, p in props.items() if p.get("node.name") == NODE_NAME), None)
    source = None
    for _ in range(4):  # a filter's source is fed by its capture half
        if (source := feeds.get(node)) is None:
            break
        node = groups.get(props[source].get("node.link-group"))
        if node is None:
            break
    if source is None:
        return {}
    p = props[source]
    routes = (info.get(p.get("device.id"), {}).get("params") or {}).get("Route") or []
    port = next((r.get("name") for r in routes if r.get("direction") == "Input"), None)
    volume = ((info[source].get("params") or {}).get("Props") or [{}])[0]
    level = max(volume.get("channelVolumes") or [1.0])  # linear amplitude
    return {
        "microphone": f"{p.get('node.description')} ({port})"
        if port
        else p.get("node.description"),
        "gain_db": round(20 * math.log10(level), 1) if level > 0 else None,
    }


class Parakeet:
    """voxtype's GGUF worker, with the model loaded once and kept.

    Protocol (crates/gguf-worker in voxtype): READY once the model is loaded,
    then per request a u32 sample count and that many f32 samples at 16 kHz
    in, one JSON line out. Returns the text and each word's confidence.
    """

    def __init__(self):
        data = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share"))
        self.config = json.dumps({"model": str(data / "voxtype/models" / args.model)})
        self.proc = None
        self.ready = False

    def start(self):
        """Start the worker loading the model; wait() waits for it."""
        self.proc = subprocess.Popen(
            [args.worker, "--engine", "parakeet", "--config-json", self.config],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        self.ready = False

    def wait(self):
        if not self.ready:
            if self.proc.stdout.readline().strip() != b"READY":
                # Reaped, so the next request starts a new one.
                self.proc.kill()
                self.proc.wait()
                self.proc = None
                raise RuntimeError("the GGUF worker did not start")
            self.ready = True

    def send(self, audio):
        """Start transcribing; receive() waits for it, so work can go between."""
        if self.proc is None or self.proc.poll() is not None:
            self.start()
        self.wait()
        x = (audio / np.float32(32768)).astype("<f4")
        self.proc.stdin.write(struct.pack("<I", len(x)) + x.tobytes())
        self.proc.stdin.flush()

    def __call__(self, audio):
        self.send(audio)
        return self.receive()

    def receive(self):
        reply = json.loads(self.proc.stdout.readline() or b"{}")
        if not reply.get("ok"):
            log(f"transcription failed: {reply.get('error', 'worker exited')}")
            # Reaped, so the next request starts a new one rather than
            # writing to this one as it dies.
            self.proc.kill()
            self.proc.wait()
            self.proc = None
            return "", []
        return reply["text"].strip(), reply.get("words", [])


class Listener:
    """Who spoke: how much like the user (None without a profile), and how
    close to the microphone, as C50 in dB."""

    def __init__(self):
        config = sherpa_onnx.SpeakerEmbeddingExtractorConfig(
            model=args.speaker, num_threads=CHECK_THREADS, provider="cpu"
        )
        self.speaker = sherpa_onnx.SpeakerEmbeddingExtractor(config)
        options = ort.SessionOptions()
        options.intra_op_num_threads = CHECK_THREADS
        self.echo = ort.InferenceSession(
            args.echo, options, providers=["CPUExecutionProvider"]
        )
        self.pool = concurrent.futures.ThreadPoolExecutor(1)
        self.lock = threading.Lock()
        self.profile = None
        if args.profile:
            self.profile = self.load_profile(Path(args.profile))

    def load_profile(self, directory):
        """The mean voice of the segments in the directory, from PROFILE_CACHE
        while neither they nor the model changed: computed, it runs TitaNet
        over all of them, 830 s of audio and 25 s of CPU on the vps
        (2026-12-12), at every start."""
        paths = sorted(directory.glob("*.wav"))
        key = hashlib.sha256(
            json.dumps(
                [args.speaker, PROFILE_SECONDS, str(directory.resolve())]
                + [(p.name, p.stat().st_size, p.stat().st_mtime_ns) for p in paths]
            ).encode()
        ).hexdigest()
        try:
            with np.load(PROFILE_CACHE, allow_pickle=False) as cached:
                if str(cached["key"]) == key:
                    log(f"voice profile from {int(cached['count'])} segments, cached")
                    return cached["profile"] if cached["count"] else None
        except FileNotFoundError:
            pass
        except Exception as e:  # a corrupt cache is built again, never fatal
            log(f"voice profile cache unreadable: {e}")
        voices = []
        for path in paths:
            with wave.open(str(path)) as w:
                audio = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16)
            if len(audio) >= PROFILE_SECONDS * RATE:
                voices.append(self.voice(audio))
        profile = self.unit(np.mean(voices, axis=0)) if voices else None
        log(f"voice profile from {len(voices)} segments in {directory}")
        try:
            PROFILE_CACHE.parent.mkdir(parents=True, exist_ok=True)
            partial = PROFILE_CACHE.with_suffix(f".{os.getpid()}.npz")
            np.savez(
                partial,
                key=key,
                count=len(voices),
                profile=profile if voices else np.zeros(0, np.float32),
            )
            partial.replace(PROFILE_CACHE)
        except OSError as e:
            log(f"voice profile not cached: {e}")
        return profile

    @staticmethod
    def unit(x):
        return x / (np.linalg.norm(x) or 1)

    def voice(self, audio):
        stream = self.speaker.create_stream()
        stream.accept_waveform(RATE, (audio / np.float32(32768)).astype(np.float32))
        stream.input_finished()
        return self.unit(np.asarray(self.speaker.compute(stream), dtype=np.float32))

    def c50(self, audio):
        """C50 over the frames Brouhaha takes for speech, the median."""
        x = (audio / np.float32(32768)).astype(np.float32)
        n = len(x)
        x = np.tile(x, -(-ECHO_SECONDS * RATE // n))  # whole copies, at least 6 s
        frames = self.echo.run(None, {"audio": x[None, None]})[0][0]
        frames = frames[: max(1, len(frames) * n // len(x))]  # the first copy
        speech = frames[:, 0] > 0.5
        if speech.sum() < 3:
            speech = frames[:, 0] >= np.percentile(frames[:, 0], 70)
        return float(np.median(frames[speech, 2]))

    def check(self, audio, use_profile):
        """Quick live check returning (matched, score_summary); runs TitaNet
        first so other voices skip Brouhaha."""
        with self.lock:
            similar = None
            if use_profile:
                similar = float(self.voice(audio) @ self.profile)
                if not math.isfinite(similar) or similar < MIN_VOICE:
                    return False, f"voice {similar:.2f}"
            c50 = self.c50(audio)
        summary = (
            "" if similar is None else f"voice {similar:.2f} "
        ) + f"C50 {c50:.0f}"
        return c50 >= MIN_C50, summary

    def similar(self, audio):
        """Cosine to the profile alone, TitaNet without Brouhaha."""
        with self.lock:
            return float(self.voice(audio) @ self.profile)

    def __call__(self, audio, similar=None):
        """(similar, c50); `similar` given is taken as it is, not computed again."""
        # The two at once: each takes up to Parakeet's time on a long segment.
        with self.lock:
            c50 = self.pool.submit(self.c50, audio)
            if similar is None and self.profile is not None:
                similar = float(self.voice(audio) @ self.profile)
            return similar, c50.result()


def sway_nodes():
    """Every container in sway's tree, or none if it can't be told: nodes
    with "id", "focused", "app_id" (Wayland) or "window_properties"
    (XWayland), and "name"."""
    try:
        node = json.loads(
            subprocess.run(
                ["swaymsg", "-t", "get_tree"], capture_output=True, text=True, timeout=2
            ).stdout
        )
    except (ValueError, subprocess.SubprocessError):
        return []
    nodes, stack = [], [node]
    while stack:
        node = stack.pop()
        nodes.append(node)
        stack += node.get("nodes", []) + node.get("floating_nodes", [])
    return nodes


def keypresses():
    """The keypress token, or None if there is none to go by."""
    try:
        return Path(args.keypresses).read_text().strip() or None
    except OSError:
        return None


def notify_segment(title, text="", *, silent=False):
    """Show a desktop notification about live speech or its verdict."""
    if args.file:
        return
    command = ["notify-send", "--app-name=auto-dictate", "--urgency=low"]
    if silent:
        command.append("--hint=boolean:suppress-sound:true")
    try:
        subprocess.run([*command, title, text], timeout=5)
    except (OSError, subprocess.SubprocessError):
        pass


expired = 0.0  # when kept segments were last expired


def keep_segment(audio, note):
    """Keep a segment's audio and its note while the bar's switch says so,
    and expire old ones hourly either way."""
    global expired
    if not args.segments or args.file:
        return
    directory = Path(args.segments)
    now = time.time()
    try:
        if now - expired >= 3600 and directory.is_dir():
            expired = now
            for f in directory.iterdir():
                if f.stat().st_mtime < now - KEEP_DAYS * 86400:
                    f.unlink()
        if not settings["keepSegments"]:
            return
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        stem = time.strftime("%Y-%m-%dT%H-%M-%S", time.localtime(now))
        stem += f".{int(now * 1000) % 1000:03d}"
        with wave.open(str(directory / f"{stem}.wav"), "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(RATE)
            w.writeframes(audio.astype(np.int16).tobytes())
        note = {
            "time": time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(now))
        } | note
        if description := settings["segmentDescription"].strip():
            note["description"] = description
        note |= microphone()
        (directory / f"{stem}.json").write_text(
            json.dumps(note, ensure_ascii=False) + "\n"
        )
    except Exception as e:  # in judge()'s finally: must not lose the segment
        log(f"  segment not kept: {e}")


cleanup = None  # voxtype-text, started on first use and again if it dies


def clean(text):
    """The text as voxtype's daemon would type it."""
    global cleanup
    if cleanup is None or cleanup.poll() is not None:
        cleanup = subprocess.Popen(
            [args.voxtype_text, args.voxtype_config],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
        )
    # One line per transcript, so no newline may reach it.
    cleanup.stdin.write(text.replace("\n", " ") + "\n")
    cleanup.stdin.flush()
    line = cleanup.stdout.readline()
    if not line:
        raise RuntimeError("voxtype-text exited")
    return line.rstrip("\n")


def send_it(text):
    """The text without a closing "send it", and whether it had one."""
    m = SEND.search(text)
    return (text[: m.start()].rstrip(" ,;"), True) if m else (text, False)


def type_text(old, new):
    """Turn the typed `old` into `new`, backspacing from where they differ.
    Whether wtype says it did."""
    keep = len(os.path.commonprefix([old, new]))
    erase, add = len(old) - keep, new[keep:]
    if args.dry_run or (not erase and not add):
        return True
    keys = ["-k", "BackSpace"] * erase
    cmd = ["wtype", *keys, "--", add] if add else ["wtype", *keys]
    if subprocess.run(cmd).returncode:
        log("  typing failed")
        return False
    return True


def press_enter():
    """Press Enter; whether wtype says it did."""
    if args.dry_run or not subprocess.run(["wtype", "-k", "Return"]).returncode:
        return True
    log("  Enter failed")
    return False


class T3Error(Exception):
    pass


class T3:
    """T3 Code's MCP endpoint, logged in with the token t3-voice-login saved.
    The token lasts 30 days, and T3 offers no refresh."""

    def __init__(self, token_file):
        self.token_file = Path(token_file)
        self.session = None
        self.ids = 0
        self.lock = threading.Lock()

    def post(self, message):
        try:
            token = json.loads(self.token_file.read_text())["access_token"]
        except (OSError, ValueError, KeyError):
            raise T3Error("no T3 login: run t3-voice-login")
        headers = {
            "authorization": f"Bearer {token}",
            "content-type": "application/json",
            "accept": "application/json, text/event-stream",
            "mcp-protocol-version": "2025-06-18",
        }
        if self.session:
            headers["mcp-session-id"] = self.session
        request = urllib.request.Request(T3_URL, json.dumps(message).encode(), headers)
        try:
            with urllib.request.urlopen(request, timeout=10) as r:
                self.session = r.headers.get("mcp-session-id") or self.session
                return r.read().decode(), r.headers.get("content-type", "")
        except urllib.error.HTTPError as e:
            if e.code == 401:
                raise T3Error("the T3 login expired: run t3-voice-login")
            if self.session and e.code in (400, 404):
                self.session = None  # T3 restarted: start a new session
            raise T3Error(f"T3 answered {e.code}")
        except OSError as e:
            raise T3Error(f"T3 unreachable: {e}")

    def rpc(self, method, params=None, notification=False):
        self.ids += 1
        message = {"jsonrpc": "2.0", "method": method}
        if not notification:
            message["id"] = self.ids
        if params is not None:
            message["params"] = params
        body, content_type = self.post(message)
        if notification or not body.strip():
            return None
        reply = None
        if "event-stream" in content_type:
            for line in body.splitlines():
                if line.startswith("data:"):
                    data = json.loads(line[5:])
                    if data.get("id") == self.ids:
                        reply = data
        else:
            reply = json.loads(body)
        if reply is None:
            raise T3Error(f"no reply to {method}")
        if "error" in reply:
            raise T3Error(reply["error"].get("message", "error"))
        return reply["result"]

    def call(self, tool, arguments):
        with self.lock:
            for attempt in (1, 2):
                try:
                    if self.session is None:
                        self.rpc(
                            "initialize",
                            {
                                "protocolVersion": "2025-06-18",
                                "capabilities": {},
                                "clientInfo": {"name": "auto-dictate", "version": "1"},
                            },
                        )
                        self.rpc("notifications/initialized", notification=True)
                    result = self.rpc(
                        "tools/call", {"name": tool, "arguments": arguments}
                    )
                    break
                except T3Error:
                    if self.session is not None or attempt == 2:
                        raise
        if result.get("structuredContent") is not None:
            data = result["structuredContent"]
        else:
            text = result["content"][0]["text"]
            try:
                data = json.loads(text)
            except ValueError:
                raise T3Error(text[:200])
        if result.get("isError") or data.get("_tag") == "OrchestratorMcpFailure":
            raise T3Error(data.get("message", "failed"))
        return data


def speakable(text):
    """The text as it should sound: Markdown taken out, code and tables left
    to the screen. The coordinator instructions ask for none of it, but a reply
    may still carry some. A streaming reply's text is final up to the first
    markup still open (OPEN_MARKUP), so speak() reads only that far."""
    text = re.sub(r"```.*?(?:```|$)", " ", text, flags=re.S)
    text = "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("|")
    )
    text = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"https?://\S+", "a link", text)
    text = re.sub(r"`([^`]*)`", r"\1", text)
    text = re.sub(r"^\s*(?:#+|[-*+]|\d+\.)\s+", "", text, flags=re.M)
    text = re.sub(r"(\*\*|\*)(\S(?:.*?\S)?)\1", r"\2", text)
    text = re.sub(r"(?<!\w)(__|_)(\S(?:.*?\S)?)\1(?!\w)", r"\2", text)  # not snake_case
    return re.sub(r"\s+", " ", text).strip()


# What speakable() leaves of markup not closed yet, as a link or emphasis
# streaming in: the text from there on may still change.
OPEN_MARKUP = re.compile(r"\*|`|\[|(?<!\w)_")


SENTENCE = re.compile(r"(?<=[.!?])\s+")
# A reply's first sentence this long is read a clause at a time, so the
# reading starts sooner: 0.6 s rather than 3.0 s on 25 words (2026-12-10).
FIRST_SPLIT_WORDS = 10
CLAUSE = re.compile(r"(?<=[,;:])\s+")


def lead_seconds():
    """The silence to play first: BLUETOOTH_LEAD if the default sink is a
    Bluetooth one."""
    try:
        out = subprocess.run(
            ["pw-metadata", "0", "default.audio.sink"],
            capture_output=True,
            text=True,
            timeout=1,
        ).stdout
    except (OSError, subprocess.TimeoutExpired):
        return 0
    return BLUETOOTH_LEAD if '"name":"bluez_' in out.replace(" ", "") else 0


class StreamDucking:
    """Adjust a single pw-play node, off the capture and playback threads."""

    def __init__(self, current_playback):
        self.current_playback = current_playback
        self.target = None
        self.event = threading.Event()
        threading.Thread(target=self.run, daemon=True).start()

    def set_target(self, playback):
        self.target = playback
        self.event.set()

    def active_target(self):
        target = self.target
        if (
            target is not None
            and settings["voiceProfile"]
            and settings["readAloud"]
            and target == self.current_playback()
        ):
            return target
        return None

    @staticmethod
    def gain(name):
        result = subprocess.run(
            ["pw-dump", name], capture_output=True, text=True, timeout=0.25, check=True
        )
        for obj in json.loads(result.stdout or "[]"):
            info = obj.get("info") or {}
            if (info.get("props") or {}).get("node.name") == name:
                return next(
                    (
                        props["volume"]
                        for props in info.get("params", {}).get("Props", [])
                        if "volume" in props
                    ),
                    None,
                )
        return None

    @staticmethod
    def set_gain(name, gain):
        # Resolve the unique node name on each call. A recycled PipeWire ID
        # could point at an unrelated stream or device after pw-play exits.
        result = subprocess.run(
            ["pw-cli", "set-param", name, "Props", json.dumps({"volume": gain})],
            capture_output=True,
            timeout=0.25,
            check=True,
        )
        if result.stderr:
            raise OSError(result.stderr.decode().strip())

    def run(self):
        attempted = original = None
        lowered = False
        failed, failures, retry_at = None, 0, 0.0  # retries, per target
        while True:
            self.event.clear()
            target = self.active_target()
            if original is not None and (original[0] != target or not lowered):
                try:
                    (name, _, _), gain = original
                    if self.gain(name) is not None:
                        self.set_gain(name, gain)
                    original = None
                except (OSError, ValueError, subprocess.SubprocessError):
                    pass  # retry restoration if the stream is still there
            if target != failed:
                failed, failures, retry_at = target, 0, 0.0
            if target != attempted and original is None:
                if not target:
                    attempted, failures = target, 0
                elif time.monotonic() >= retry_at:
                    try:
                        name = target[0]
                        gain = self.gain(name)
                        if gain is None:  # pw-play may not have its node yet
                            raise ValueError(f"no volume for {name}")
                        if gain > 0 and target == self.active_target():
                            # A failed command may already have reached PipeWire.
                            original = target, gain
                            lowered = False
                            self.set_gain(name, gain * DUCK_GAIN)
                            lowered = True
                        attempted, failures = target, 0
                    except (OSError, ValueError, subprocess.SubprocessError) as e:
                        # Retry while the target is current; a lowered volume
                        # is restored above first.
                        failures += 1
                        if failures >= DUCK_TRIES:
                            log(f"  could not lower the reading volume: {e}")
                            attempted, failures = target, 0
                        else:
                            retry_at = time.monotonic() + 0.05 * 2**failures
            self.event.wait(0.05 if self.target or original is not None else None)


class Speaker:
    """Reads text aloud with Kokoro, a sentence at a time, and can be cut off
    knowing how much was heard. On 6 threads Kokoro makes a sentence in a
    third of its playing time, so only a reply's first sentence waits on it."""

    def __init__(self, model_dir):
        self.model_dir = Path(model_dir)
        self.tts = None
        self.queue = queue.Queue()
        self.lock = threading.Lock()
        # Notified when a sentence is queued: run() waits on it while idle,
        # rather than waking 20 times a second for nothing.
        self.queued = threading.Condition(self.lock)
        self.generation = 0  # bumped by stop(), which drops what is queued
        self.player = None  # pw-play, while a reply is read
        self.player_name = None
        self.ducking = StreamDucking(self.current_playback)
        self.started = None  # when the player was given its first audio
        self.played = []  # (sentence, reply, seconds) written to the player
        self.held = None  # (since, remaining sentences, words heard) of a cut
        self.making = None  # (sentence, reply) being synthesized
        try:
            self.pace = float(PACE_FILE.read_text())
        except (OSError, ValueError):
            # Kokoro's own pace read slow; 1.1 still did (2026-12-10).
            self.pace = 1.21
        threading.Thread(target=self.run, daemon=True).start()

    def load(self):
        kokoro = sherpa_onnx.OfflineTtsKokoroModelConfig(
            model=str(self.model_dir / "model.onnx"),
            voices=str(self.model_dir / "voices.bin"),
            tokens=str(self.model_dir / "tokens.txt"),
            data_dir=str(self.model_dir / "espeak-ng-data"),
            lexicon=str(self.model_dir / "lexicon-us-en.txt"),
        )
        # 8 threads is only 0.1 s faster on a short sentence; 6 leaves the
        # capture loop room to hear a barge-in while a reply is made.
        config = sherpa_onnx.OfflineTtsConfig(
            model=sherpa_onnx.OfflineTtsModelConfig(
                kokoro=kokoro, num_threads=6, provider="cpu"
            )
        )
        self.tts = sherpa_onnx.OfflineTts(config)

    def say(self, text, reply=None):
        if not settings["readAloud"]:
            return
        with self.lock:
            generation = self.generation
            idle = self.player is None and self.making is None and self.queue.empty()
            for sentence in SENTENCE.split(text):
                if not sentence.strip():
                    continue
                if self.held is not None:  # read once resumed, after the rest
                    self.held[1].append((sentence.strip(), reply))
                elif idle:
                    idle = False
                    # Nothing is playing, so this sentence keeps the reply
                    # silent until it is made: a long one goes a clause at
                    # a time, the rest being made while the first plays.
                    long = len(sentence.split()) >= FIRST_SPLIT_WORDS
                    for part in (
                        CLAUSE.split(sentence.strip()) if long else [sentence.strip()]
                    ):
                        self.queue.put((generation, part, reply))
                else:
                    self.queue.put((generation, sentence.strip(), reply))
            self.queued.notify()

    @property
    def busy(self):
        with self.lock:
            return self.player is not None or not self.queue.empty()

    def position(self):
        """The playing sentence's index and elapsed seconds, with the lock held."""
        if self.player is None:
            return None
        elapsed = time.monotonic() - self.started
        for index, (_, _, seconds) in enumerate(self.played):
            if elapsed < seconds:
                return index, elapsed
            elapsed -= seconds
        return None

    def length(self):
        """Seconds of audio written to the player; with the lock held."""
        return sum(seconds for _, _, seconds in self.played)

    def current_playback(self):
        """Identify the audible playback at speech onset."""
        with self.lock:
            if (position := self.position()) is not None:
                return self.player_name, self.started, self.played[position[0]][1]
        return None

    def duck(self, playback, enabled=True):
        with self.lock:
            if enabled:
                self.ducking.set_target(playback)
            elif self.ducking.target == playback:
                self.ducking.set_target(None)

    def hold(self, playback, any_voice=False):
        """Hold the reply heard at onset, if it is still playing; without a
        voice profile only for `any_voice`."""
        with self.lock:
            position = self.position()
            if (
                position is None
                or not (settings["voiceProfile"] or any_voice)
                or not settings["readAloud"]
            ):
                return None
            index, elapsed = position
            sentence, reply, seconds = self.played[index]
            if playback != (self.player_name, self.started, reply):
                return None
            words = [
                word
                for previous, source, _ in self.played[:index]
                if source == reply
                for word in previous.split()
            ]
            part = sentence.split()
            words += part[: int(len(part) * elapsed / seconds)]
            heard = " ".join(words[-HEARD_WORDS:])
            rest = [(text, source) for text, source, _ in self.played[index:] if text]
            if self.making is not None:
                rest.append(self.making)
            while not self.queue.empty():
                rest.append(self.queue.get_nowait()[1:])
            self.generation += 1
            self.close(kill=True)
            self.held = held = (time.monotonic(), rest, heard)
        log(f"  barge-in, heard {heard!r}")
        return held

    def resume(self, held=None):
        """Read on from where hold() cut off, then what came meanwhile."""
        with self.lock:
            if self.held is None or (held is not None and self.held is not held):
                return False
            rest, self.held = self.held[1], None
            for sentence, reply in rest:
                self.queue.put((self.generation, sentence, reply))
            self.queued.notify()
        log(f"  resumed, {len(rest)} sentences")
        return True

    def drop_held(self, held):
        """Drop what hold() kept, and what came meanwhile."""
        with self.lock:
            if self.held is not held:
                return
            self.held = None
        log("  held reading dropped")

    def step_pace(self, factor):
        low, high = PACE_RANGE
        with self.lock:
            self.pace = min(high, max(low, self.pace * factor))
            pace = self.pace
        log(f"  pace {pace:.2f}")
        try:
            PACE_FILE.parent.mkdir(parents=True, exist_ok=True)
            PACE_FILE.write_text(f"{pace:.3f}\n")
        except OSError as e:
            log(f"pace not saved: {e}")

    def cue(self, notes=(660, 880)):
        """A short, soft chime: two notes rising, a message is being sent;
        falling (WARN_NOTES), the user's speech was skipped or the message
        failed to send; three falling
        (CLEAR_NOTES), the context was cleared."""
        if not settings["readAloud"] or not settings["soundCues"] or args.dry_run:
            return
        rate = 24000
        t = np.arange(int(rate * 0.07)) / rate
        fade = np.minimum(1, np.minimum(t, t[::-1]) / 0.01)
        notes = [np.sin(2 * np.pi * f * t) * fade * 0.15 for f in notes]
        pcm = np.concatenate([np.zeros(int(rate * lead_seconds())), *notes])
        player = self.start_player(rate)
        try:
            player.stdin.write((pcm * 32767).astype("<i2").tobytes())
            player.stdin.close()
        except (BrokenPipeError, ValueError):
            pass
        threading.Thread(target=player.wait, daemon=True).start()

    def stop(self):
        """Stop reading and drop what is queued."""
        with self.lock:
            self.generation += 1
            self.held = None
            while not self.queue.empty():
                self.queue.get_nowait()
            if self.player is not None:
                self.close(kill=True)

    def close(self, kill=False):
        """Close the player; with the lock held."""
        player, self.player = self.player, None
        self.player_name = None
        self.ducking.set_target(None)
        self.played, self.started = [], None
        if kill:
            player.kill()
        else:
            player.stdin.close()
        threading.Thread(target=player.wait, daemon=True).start()
        set_speaking(False)

    @staticmethod
    def start_player(rate, pipe=1 << 20, name="auto-dictate-voice"):
        """pw-play for raw samples, by default with a pipe that holds 23 s of
        speech (1 MiB, as much as a user may set), so writing seldom waits
        for playback; when it does, it waits outside the lock."""
        player = subprocess.Popen(
            [
                "pw-play",
                "--raw",
                "--rate",
                str(rate),
                "--channels",
                "1",
                "--format",
                "s16",
                "--properties",
                f"{{ node.name = {name} media.role = Communication }}",
                "-",
            ],
            stdin=subprocess.PIPE,
        )
        fcntl.fcntl(player.stdin.fileno(), fcntl.F_SETPIPE_SZ, pipe)
        return player

    def run(self):
        # Loaded and warmed up now rather than on the first reply, which
        # would wait 1.2 s for the load and 0.35 s more for the first
        # sentence's run through the model (2026-12-10).
        try:
            self.load()
            self.tts.generate("Hi.", sid=VOICE_ID, speed=self.pace)
        except Exception as e:
            log(f"speech failed to load: {e}")
            self.tts = None
        while True:
            with self.lock:
                while self.held is None and self.player is None and self.queue.empty():
                    self.queued.wait()
            held = self.held  # set to None by other threads
            if held is not None:
                # Waiting on whether the speech that cut it off was meant
                # for it; what streams in meanwhile waits in the queue.
                if time.monotonic() - held[0] > HELD_MAX:
                    self.drop_held(held)
                time.sleep(0.05)
                continue
            if (
                recording or commit_at is not None or commits_queued
            ) and self.player is None:
                # The user is speaking (a segment is open, or its commit
                # waits on whether they go on): a reply waits until they are
                # done rather than starting over them.
                time.sleep(0.05)
                continue
            reading, take = settings["readAloud"], None
            with self.lock:
                try:
                    item = self.queue.get_nowait()
                except queue.Empty:
                    item = None
                # Taken and marked as being made at once, so hold() always
                # finds it in the queue or in `making`.
                if item and item[0] == self.generation and reading:
                    take, self.making = item, item[1:]
            if item is None:
                time.sleep(0.05)
                # Switched off in the bar: what is still playing stops too.
                if self.busy and not settings["readAloud"]:
                    log("  reading switched off")
                    self.stop()
                with self.lock:
                    # Done once everything written has had time to play.
                    if self.player is not None:
                        if time.monotonic() - self.started > self.length() + 0.3:
                            self.close()
                continue
            if take is None:  # dropped by stop() or hold(), or reading is off
                continue
            generation, sentence, reply = take
            try:
                if self.tts is None:
                    self.load()
                audio = self.tts.generate(sentence, sid=VOICE_ID, speed=self.pace)
            except Exception as e:
                log(f"speech failed: {e}")
                with self.lock:
                    self.making = None
                continue
            samples = np.clip(np.asarray(audio.samples, dtype=np.float32), -1, 1)
            pcm = (samples * 32767).astype("<i2").tobytes()
            seconds = len(samples) / audio.sample_rate
            with self.lock:
                self.making = None
                if generation != self.generation:
                    continue
                log(f"  speak: {sentence!r}")
                if args.dry_run:
                    continue
                if self.player is None:
                    self.player_name = f"auto-dictate-voice-{uuid.uuid4().hex}"
                    self.player = self.start_player(
                        audio.sample_rate, name=self.player_name
                    )
                    self.started = time.monotonic()
                    lead = lead_seconds()
                    if lead:
                        self.played.append(("", reply, lead))
                        pcm = bytes(2 * int(lead * audio.sample_rate)) + pcm
                    set_speaking(True)
                elif time.monotonic() - self.started > self.length():
                    # The player ran dry in between: time from now on.
                    self.ducking.set_target(None)
                    self.started = time.monotonic() - self.length()
                self.played.append((sentence, reply, seconds))
                player = self.player
            try:
                player.stdin.write(pcm)
                player.stdin.flush()
            except (BrokenPipeError, ValueError):  # stopped meanwhile
                pass


class Voice:
    """Talking to a T3 thread rather than dictating into it.

    While a T3 window, focused or not, shows a coordinator thread (its
    title is "project / thread title"), the user's English is sent to that
    thread through T3's MCP endpoint, an utterance at a time, and its new assistant text
    is read aloud as it streams, until another thread is talked to or the
    user types to this one: replies to a typed message stay silent. A chime
    says a message is going; a soft hum, that the agent is running a turn.
    A message within RESTART of the last one to the thread restarts its turn.

    Speech holds the reading after a voice profile match. If the segment
    turns out to be noise or a backchannel ("mhm"), the reading goes on
    from the sentence it cut; otherwise the message sent ends with what was
    heard, [interrupted while hearing: "..."], and then SPOKEN. The notes go last
    because T3 shows a message from its tools by its first line. Said alone, "stop", "repeat
    that", "slower" and "faster" act on the reading and send nothing."""

    def __init__(self):
        self.project = args.coordinator_project
        self.t3 = T3(args.t3_token)
        self.speaker = Speaker(args.tts)
        self.lock = threading.Lock()
        self.thread = None  # the T3 thread read aloud
        self.after = None  # its items up to this position are dealt with
        self.spoken = {}  # item id: how much of its speakable text is queued
        self.complained = None  # the last error told, so it is told once
        # The thread when last read: working (for wait()) includes "waiting",
        # idle while background tasks run, which T3 won't restart; running
        # doesn't; active (for the hum) also leaves out waiting on a thread.
        self.working = self.running = False
        self.active = threading.Event()  # the hum waits on it
        self.fresh = set()  # titles whose next message starts a fresh session
        self.last = None  # (thread, the end of its speech) of the last message
        self.reply = ""  # the reply read last, all of it, for "repeat that"
        # Whether the user's last message to the followed thread, up to
        # `after`, was spoken: its replies are read aloud only then.
        self.aloud = True
        # Bumped by each send: a read of the thread begun before it must
        # neither read aloud nor move `after`, or a reply is read again.
        self.sent = 0
        # Set by each send, so read() reads the thread at once rather than
        # after its idle poll, and waits for the first.
        self.sent_event = threading.Event()
        threading.Thread(target=self.read, daemon=True).start()
        threading.Thread(target=self.hum, daemon=True).start()

    def hum(self):
        """Play the working hum while the agent runs a turn and nothing else
        plays: one stream for as long as that lasts, written 0.1 s at a time
        into a pipe that holds little more, so it stops within 0.25 s, faded
        out rather than cut, which would click."""
        rate = 16000
        t = np.arange(int(rate * WORKING_SWELL)) / rate
        swell = 0.65 + 0.35 * np.sin(2 * np.pi * t / WORKING_SWELL)
        wave_ = np.sin(2 * np.pi * WORKING_HZ * t) + 0.3 * np.sin(
            4 * np.pi * WORKING_HZ * t
        )
        loop = wave_ / 1.3 * swell * WORKING_LEVEL
        step = rate // 10
        pieces = [loop[i : i + step] for i in range(0, len(loop), step)]
        delay = np.zeros(int(rate * WORKING_DELAY))
        fade_in = np.minimum(
            1, np.arange(int(rate * WORKING_FADE)) / (rate * WORKING_FADE)
        )
        fade_out = np.linspace(1, 0, step)

        def pcm(samples):
            return (samples * 32767).astype("<i2").tobytes()

        player, i = None, 0
        while True:
            if player is None:
                self.active.wait()  # no turn running: nothing to hum for
            on = (
                self.active.is_set()
                and settings["readAloud"]
                and settings["soundCues"]
                and not args.dry_run
                and not recording
                and not self.speaker.busy
                and self.speaker.held is None
            )
            try:
                if not on:
                    if player is not None:
                        player.stdin.write(pcm(pieces[i] * fade_out))
                        player.stdin.close()
                        threading.Thread(target=player.wait, daemon=True).start()
                        player = None
                    time.sleep(0.1)
                    continue
                if player is None:
                    player = Speaker.start_player(rate, 4096, "auto-dictate-working")
                    i, faded = 0, 0
                    player.stdin.write(pcm(delay))  # blocks while the pipe is full
                piece = pieces[i]
                if faded < len(fade_in):
                    ramp = fade_in[faded : faded + len(piece)]
                    piece = piece * np.pad(
                        ramp, (0, len(piece) - len(ramp)), constant_values=1
                    )
                    faded += len(piece)
                player.stdin.write(pcm(piece))
                player.stdin.flush()
            except (BrokenPipeError, ValueError):
                player = None
                continue
            i = (i + 1) % len(pieces)

    def wait(self, limit=180):
        """With --file: wait for the reply to be read before exiting."""
        deadline = time.monotonic() + limit
        while time.monotonic() < deadline:
            time.sleep(POLL_IDLE * 1.5)  # a read after the last change
            if not self.working and not self.speaker.busy:
                return

    def target(self, nodes):
        """The thread title, if a T3 window shows a coordinator thread,
        focused or not; the focused one first if several do."""
        for node in sorted(nodes, key=lambda n: not n.get("focused")):
            project, sep, title = (node.get("name") or "").partition(" / ")
            if node.get("app_id") == T3_APP_ID and sep and project == self.project:
                return title
        return None

    def playback(self, text):
        """Act on a playback command; whether the text was one."""
        if STOP_READING.match(text):
            log("  stop reading")
            self.speaker.stop()
        elif REPEAT.match(text):
            log("  repeat")
            self.speaker.stop()
            with self.lock:
                reply = self.reply
            self.speaker.say(reply)
        elif SLOWER.match(text) or FASTER.match(text):
            self.speaker.step_pace(1 / PACE_STEP if SLOWER.match(text) else PACE_STEP)
            if not self.speaker.resume():
                # Not held (no voice profile): read the sentence again at the
                # new pace, as a cut-off reading resumes.
                held = self.speaker.hold(self.speaker.current_playback(), True)
                if held is not None:
                    self.speaker.resume(held)
        else:
            return False
        return True

    def clear(self, title):
        """Start the next message to this thread in a fresh session; what a
        reply was cut off at means nothing there, so it is dropped."""
        self.speaker.stop()
        self.fresh.add(title)
        self.speaker.cue(CLEAR_NOTES)
        log(f"  voice: next message to {title!r} starts fresh")
        notify_segment(
            "Voice mode", "Context cleared: the next message starts a fresh session"
        )

    def send(self, text, title=None, thread=None, start=None, end=None):
        """Send through T3's API, to the thread given or the voice project
        thread of this title, on the worker, so messages go in the order
        said. Then read aloud what the thread gets after its last item
        before the message. `start` and `end` are the speech's, on the
        segment clock.

        The chime plays first, not once T3 has the message: its round trip
        took 0.17s median and 0.74s p90 over 2026-12-03..10, longer than
        transcribing. A failure gets WARN_NOTES after it, and a notice."""
        self.speaker.cue()
        try:
            if thread is None:
                thread = self.find(title)
            if thread is None:
                raise T3Error(f"no coordinator thread called {title!r}")
            last = self.t3.call(
                "t3_thread_read",
                {
                    "threadId": thread,
                    "view": "activity",
                    "limit": 1,
                    "maxCharsPerItem": 1,
                },
            )["items"]
            message = {"threadId": thread, "message": text, "mode": "auto"}
            if title in self.fresh:
                message["freshContext"] = True
            elif (
                self.last
                and self.last[0] == thread
                and start is not None
                and self.last[1] is not None
                and start - self.last[1] <= RESTART
                and self.running
            ):
                message["mode"] = "restart"
                log(
                    f"  voice: restart, after {(start - self.last[1]) * FRAME / RATE:.1f}s"
                )
            try:
                self.t3.call("t3_thread_send", message)
            except T3Error as e:
                # The turn may have ended since the thread was last read;
                # then the message starts a new one rather than being lost.
                if message["mode"] != "restart" or "no running turn" not in str(e):
                    raise
                log("  voice: the turn had ended, sent as a new one")
                message["mode"] = "auto"
                self.t3.call("t3_thread_send", message)
            self.fresh.discard(title)
            self.last = (thread, end)
        except T3Error as e:
            self.speaker.cue(WARN_NOTES)
            self.complain(e)
            return
        with self.lock:
            self.sent += 1
            self.thread, self.spoken, self.aloud = thread, {}, True
            self.after = last[-1]["position"] if last else -1
        self.sent_event.set()
        log(f"  voice: following {thread}")
        self.complained = None

    def complain(self, error):
        log(f"  voice: {error}")
        if str(error) != self.complained:
            self.complained = str(error)
            notify_segment("Voice mode", str(error))

    def find(self, title):
        """The coordinator thread with this title, the one updated last if
        several have it."""
        projects = self.t3.call("t3_project_list", {"limit": 200})["projects"]
        ids = [
            p["id"]
            for p in projects
            if p["title"] == self.project and not p.get("deletedAt")
        ]
        if not ids:
            raise T3Error(f"no T3 project called {self.project}")
        threads = []
        for project in ids:
            threads += self.t3.call(
                "t3_thread_list", {"projectId": project, "limit": 50}
            )["threads"]
        named = sorted(
            (t for t in threads if t["title"] == title), key=lambda t: t["updatedAt"]
        )
        return named[-1]["threadId"] if named else None

    def read(self):
        """Read the followed thread's new assistant text aloud as it comes."""
        while True:
            with self.lock:
                thread, after, sent, aloud = (
                    self.thread,
                    self.after,
                    self.sent,
                    self.aloud,
                )
            if thread is None:
                self.sent_event.wait()
                self.sent_event.clear()
                continue
            # Messages only, and every page of them (hasMore: T3 ends a page
            # near 20,000 characters). As activity, a background agent's item,
            # running while it waits, held `after` back and the reply after it
            # off the page.
            try:
                items, page_after = [], after
                while True:
                    result = self.t3.call(
                        "t3_thread_read",
                        {
                            "threadId": thread,
                            "view": "messages",
                            "afterPosition": page_after,
                            "limit": 50,
                            "maxCharsPerItem": 20000,
                        },
                    )
                    items += result["items"]
                    if not result.get("hasMore") or not result["items"]:
                        break
                    page_after = result["items"][-1]["position"]
                info = result["thread"]
                status = info["status"]
            except (T3Error, LookupError, TypeError, ValueError) as e:
                self.active.clear()  # no hum for a thread it can't see
                self.complain(e)
                time.sleep(POLL_IDLE)
                continue
            self.running = status in ("preparing", "queued", "starting", "running")
            self.working = working = self.running or status == "waiting"
            if self.running and not info.get("blockedOnThreadWait"):
                self.active.set()
            else:
                self.active.clear()
            # Dealt with: the messages up to the first still streaming. Their
            # positions are the activity's, so they skip numbers. A user
            # message without SPOKEN was typed (or sent by another thread):
            # what follows it stays silent until the next spoken one.
            done, done_aloud, settled = after, aloud, True
            for item in items:
                finished = item["status"] != "running"
                if item["type"] == "user_message":
                    aloud = item["text"].rstrip().endswith(SPOKEN)
                elif item["type"] == "assistant_message" and aloud:
                    self.speak(thread, sent, item, finished)
                settled = settled and finished
                if settled:
                    done, done_aloud = item["position"], aloud
            with self.lock:
                if self.thread == thread and self.sent == sent and done != after:
                    self.after, self.aloud = done, done_aloud
            self.sent_event.wait(
                POLL_RUNNING
                if working or info.get("pendingBackgroundTasks")
                else POLL_IDLE
            )
            self.sent_event.clear()

    def speak(self, thread, sent, item, finished):
        """Queue the item's text not yet queued: while it streams, up to its
        last sentence end; once finished, all of it."""
        text = speakable(item["text"])
        with self.lock:
            if self.thread != thread or self.sent != sent:
                return
            self.reply = text
            start = self.spoken.get(item["itemId"], 0)
            end = len(text)
            if not finished:
                open_ = OPEN_MARKUP.search(text)
                final = text[: open_.start()] if open_ else text
                ends = [m.end() for m in re.finditer(r"[.!?](?=\s)", final)]
                end = max([e for e in ends if e > start], default=start)
            if end <= start:
                return
            self.spoken[item["itemId"]] = end
        self.speaker.say(text[start:end], reply=(sent, item["itemId"]))


def agreed_sentences(before, now):
    """How many of `now`'s words are final: the run that `before` has too,
    same words at much the same time, cut back to its last sentence end."""
    same = 0
    for a, b in zip(before, now):
        if a["text"] != b["text"] or abs(a["t0"] - b["t0"]) > SAME_TIME:
            break
        same += 1
    while same and not now[same - 1]["text"].endswith(SENTENCE_END):
        same -= 1
    return same


def focused_window(nodes):
    """The focused sway node, or None."""
    return next((n for n in nodes if n.get("focused")), None)


class Utterance:
    """What was said since the last commit, or typed since the last long
    pause, and is not final yet; the audio it came from, and the words of
    the last pass over that audio.

    Dictated, each segment is typed as soon as it is transcribed; talked to
    a coordinator thread, it waits for commit()."""

    told_keypresses = False  # whether auto-submit said it can't work

    def __init__(self):
        self.audio = np.zeros(0, dtype=np.int16)
        self.typed, self.words, self.end, self.window = "", [], None, None
        self.shown = ""  # self.typed as cleaned, which is what is on screen
        self.keys = None  # the keypress token after typing
        self.start = None  # where its first segment's speech started
        self.title = None  # the coordinator thread talked to, if not dictated
        self.talking = False
        self.note = ""  # what was heard of a reply the speech interrupted
        self.pending = False  # whether a commit has something to do
        self.finalized = False  # whether drop_final left text on screen
        self.closed = False  # whether a segment ended it: none continues it
        self.committed = False  # whether a commit came since its last segment

    def follows(self, start, window, joined=False):
        """`joined`: the segment began before this utterance's commit was
        due, which continues it however long the pause (see joins())."""
        return (
            self.end is not None
            and not self.closed
            and (joined or start - self.end <= CONTINUE)
            and window == self.window
            and (window is not None or args.file)
            # Talked to, it goes to the thread whichever window has focus.
            and (self.talking or self.untouched())
        )

    def untouched(self):
        """Whether no key was pressed since the text was typed, as far as
        can be told. An unreadable token counts as a press."""
        if not args.keypresses:
            return True
        if self.keys is not None and keypresses() == self.keys:
            return True
        log("  typed in between: starting anew")
        return False

    @staticmethod
    def place(nodes):
        """Where a segment goes now: the focused window's id, or ("voice",
        title) for a coordinator thread talked to, and that title."""
        focused = focused_window(nodes)
        # Auto-send off in the bar: a coordinator thread is dictated into like
        # any other window, and only while it is focused.
        title = voice.target(nodes) if voice and settings["autoSend"] else None
        if title is not None or (voice and args.file and args.coordinator_thread):
            return ("voice", title), title
        return focused and focused.get("id"), None

    def joins(self, start, joined):
        """Whether a segment is part of this utterance's last turn, as one
        segment held through a pause that short did while segments ended
        later: then its text is judged with this one's. That is, `joined`:
        the capture loop saw its speech begin before the commit was due."""
        if (
            not joined
            or self.committed  # the commit was due before this one's
            or self.end is None
            or self.closed
            or len(self.audio) >= MAX_UTTERANCE * FRAME
        ):
            return False
        window, _ = self.place([] if args.file else sway_nodes())
        return self.follows(start, window, joined=True)

    def add(
        self,
        audio,
        text,
        words,
        start,
        end,
        transcribe,
        overheard=None,
        revised=None,
    ):
        """Type or keep the segment's text. `revised` is the text and words
        of a pass over this utterance's audio and the segment's, made when
        the segment joins it (see joins())."""
        nodes = [] if args.file else sway_nodes()
        if focused := focused_window(nodes):
            # Where the text went, for the log; not the title, which can
            # hold what was typed.
            app = focused.get("app_id") or (focused.get("window_properties") or {}).get(
                "class"
            )
            log(f"  window: {app}")
        window, title = self.place(nodes)
        talking = isinstance(window, tuple)
        # Commands said alone, which a segment joining this utterance is not.
        if talking and revised is None:
            # These act at once, and on nothing said before.
            if CLEAR.match(text):
                self.commit()
                self.__init__()
                voice.clear(title)
                return
            if voice.playback(text):
                return
        elif (
            not talking
            and revised is None
            and any(c.match(text) for c in PLAYBACK)
            and len(WORD.findall(text)) == 1
        ):
            # Let through for coordinator threads only: a lone word is too
            # often misheard to type.
            log("  playback command outside a coordinator thread, dropped")
            return
        follows = self.follows(start, window, joined=revised is not None)
        if revised is not None and not follows:
            # Judged only as part of it, it means nothing elsewhere.
            log("  moved on while it was judged: dropped")
            return
        if SEND.match(text):
            # A "send it" of its own: commit what is open at once, left as it
            # is, rather than a pass over the utterance with "send it" on the
            # end. Dictated, Enter goes to what is focused even with nothing
            # open; talked, it alone sends nothing.
            if talking or self.talking:
                self.commit()  # what was said goes, wherever it went
            if talking:
                return
            if follows and not type_text(self.shown, self.shown.rstrip()):
                self.__init__()
                return
            log("  send")
            press_enter()
            self.__init__()
            return
        if follows and len(self.audio) >= MAX_UTTERANCE * FRAME:
            # Logged to see whether it happens: only when the cap alone ends it.
            log(
                f"  max utterance: {len(self.audio) / RATE:.1f}s not final, "
                f"starting anew after {self.typed.rstrip()!r}"
            )
            follows = False
        if follows:
            buffer = np.concatenate([self.audio, audio])
            # An empty pass is one that failed: the segment is appended.
            whole, now = revised if revised is not None else transcribe(buffer)
            if not whole:  # the worker failed: append the segment as it is
                whole, now = f"{self.typed.rstrip()} {text}", []
            log(f"  revised: {self.typed.rstrip()!r} -> {whole!r}")
            final = agreed_sentences(self.words, now)
        else:
            # A message open goes first, as it was. Dictated text is on
            # screen already: Enter now would split it from what follows
            # (the cap above), or go where the text did not (a new window).
            if self.talking:
                self.commit()
            self.__init__()
            self.start, self.title, self.talking = start, title, talking
            buffer, whole, now, final = audio, text, words, 0
        cleaned, send = send_it(clean(whole))
        if cleaned != whole or send:
            log(f"  cleaned: {cleaned!r}" + (", send" if send else ""))
        if talking:
            if cleaned and overheard and not self.note:
                self.note = f'[interrupted while hearing: "{overheard}"]'
            shown = cleaned
        else:
            # The space a following segment needs, unless the prompt is sent.
            shown = cleaned + " " if cleaned and not send else cleaned
            if not type_text(self.shown, shown):
                # What is on screen is unknown: nothing to revise or submit.
                self.__init__()
                return
        self.audio, self.typed, self.words = buffer, whole + " ", now
        self.shown = shown
        self.end, self.window = end, window
        self.committed = False
        # Text made final stays on screen, and still wants its Enter.
        self.pending = bool(cleaned) or self.finalized
        if args.keypresses and not talking:
            self.keys = keypresses()
        if send:
            if talking:
                self.commit()
            else:
                press_enter()
            self.__init__()
            return
        # Talked, the message is whole: its words are not split from it.
        if final and not talking:
            self.drop_final(final)

    def commit(self):
        """Send what is open: the message to the thread, or Enter on what
        was typed while the bar's "autoSubmit" is on and it is still where
        it was typed. A dictation left uncommitted stays open, for a
        segment to continue."""
        if not self.pending:
            return
        self.pending = False
        if self.talking:
            if not settings["autoSend"] and not args.file:
                # Switched off while the commit waited: nothing goes.
                log("  voice: auto-send off, not sent")
                self.__init__()
                return
            message = self.shown.strip()
            if self.note and self.title not in voice.fresh:
                message += "\n\n" + self.note  # a fresh session has no use for it
            message += "\n\n" + SPOKEN
            log(f"  voice: send {message!r}")
            voice.send(
                message,
                self.title,
                args.coordinator_thread if args.file else None,
                self.start,
                self.end,
            )
            self.__init__()
            return
        if not settings["autoSubmit"]:
            return
        # Only where it can tell that the text is still as typed: in the
        # window it went to, with no key pressed since.
        if not args.keypresses and not (args.file and args.dry_run):
            log("  auto-submit needs --keypresses: not sent")
            if not Utterance.told_keypresses:
                Utterance.told_keypresses = True
                notify_segment(
                    "Auto-submit", "Needs keypress-activity to tell edits: not sent"
                )
            return
        if args.file and not args.dry_run:
            log("  auto-submit: no window to check in a file run, not sent")
            return
        if not args.file:
            focused = focused_window(sway_nodes())
            if self.window is None or (focused and focused.get("id")) != self.window:
                log("  auto-submit: focus moved, not sent")
                self.__init__()
                return
        if not self.untouched():
            self.__init__()
            return
        log("  auto-submit")
        if type_text(self.shown, self.shown.rstrip()):
            press_enter()
        self.__init__()

    def drop_final(self, n):
        """Leave the first n words as typed for good, and their audio out of
        later passes. The cut falls in the pause after the last of them."""
        done, rest = self.words[:n], self.words[n:]
        prefix = " ".join(w["text"] for w in done)
        if not self.typed.startswith(prefix):
            # Logged to see whether it happens: nothing turns final then, and
            # every pass is longer until MAX_UTTERANCE.
            log(f"  words don't spell the text: {prefix!r} vs {self.typed!r}")
            return
        # Cleanup may reach across the cut, as a restart that repeats the
        # sentence before it does; then the screen isn't the final text
        # followed by the rest, and nothing turns final yet.
        shown = clean(prefix)
        if not self.shown.startswith(shown):
            log(f"  cleanup spans the cut: {shown!r} vs {self.shown!r}")
            return
        t1 = done[-1]["t1"]
        cut = (t1 + rest[0]["t0"]) // 2 if rest else t1 + 300  # ms
        self.audio = self.audio[cut * RATE // 1000 :]
        self.typed = self.typed[len(prefix) :].lstrip()
        self.shown = self.shown[len(shown) :].lstrip()
        self.words = [{**w, "t0": w["t0"] - cut, "t1": w["t1"] - cut} for w in rest]
        self.finalized = True
        log(f"  final: {prefix!r}, {len(self.audio) / RATE:.1f}s left")


def unknown_words(text, vocabulary):
    """Words of the text not in the list; an acronym like "PR" counts as known."""
    return [
        w
        for w in WORD.findall(text)
        if w.lower() not in vocabulary and not (w.isupper() and len(w) <= 5)
    ]


def is_english(text, identifier, vocabulary):
    """Whether the text reads as English, and why. The unknown words are
    counted, not named, to keep the text out of the log."""
    unknown = len(unknown_words(text, vocabulary))
    if not unknown:
        return True, "all listed"
    if len(WORD.findall(text)) <= SHORT_WORDS:
        return False, f"{unknown} unknown words"
    lang, confidence = identifier.classify(text)
    english = lang == "en" and confidence >= MIN_CONFIDENCE
    return english, f"{lang} {confidence:.2f}, {unknown} unknown words"


def foreign(text, identifier, vocabulary):
    """Whether the text is clearly not English, as its likeliest language
    and English's chance, "de 0.98, en 0.000"; None if it could be."""
    if len(WORD.findall(text)) <= SHORT_WORDS or not unknown_words(text, vocabulary):
        return None
    ranked = identifier.rank(text)
    english = dict(ranked).get("en", 0.0)
    if english >= MAX_ENGLISH:
        return None
    lang, confidence = ranked[0]
    return f"{lang} {confidence:.2f}, en {english:.3f}"


def judge(
    audio,
    ended,
    transcribe,
    listener,
    identifier,
    vocabulary,
    report,
    before=None,
    unfinished=False,
    on_voice=None,
    live=False,
):
    """The segment's text and words, whether it is a lone word to hold, and,
    for a segment that continues an utterance, the text and words of the
    pass over both. The text is None if it is something other than English,
    "" if it is nothing to go by (noise, a lone word). `ended` says what
    ended the segment, for the log.

    `before` is the audio of the utterance the segment joins (see
    Utterance.joins()). The text is judged with it, as one, as it was while a pause that short did not
    end a segment; who spoke is judged on the segment alone.

    `unfinished`: Smart Turn said the speaker isn't done. Text too short,
    unsure or not English yet is then held like a lone word, and judged with
    what follows, as one segment held through the pause was.

    `live`: the live voice check matched the segment, so it is most likely
    the user's and Parakeet starts at once, as before the voice gate."""
    seconds = len(audio) / RATE
    if not args.file and (app := other_recorder()):
        log(f"{seconds:.1f}s: dropped, {app} is recording")
        return None, [], False, None
    started = time.monotonic()
    # Another voice is skipped whatever it says, so it is told before
    # Parakeet: it would keep the worker, and the user's next segment
    # queued behind it, busy for the whole segment. A segment the live
    # check matched skips the gate, which would only add TitaNet's time.
    # Replayed on the vps (2026-12-11, 286 s of four others' speech with the
    # user's in its pauses): the same verdicts, Parakeet on 40 s of audio
    # rather than 222 s, and 30% less CPU.
    similar = None
    if listener.profile is not None and settings["voiceProfile"] and not live:
        similar = listener.similar(audio)
        if similar < MIN_VOICE:
            why = f"voice profile {similar:.2f}"
            log(
                f"{seconds:.1f}s {ended} -> {time.monotonic() - started:.2f}s"
                f" not transcribed, skipped, {why}"
            )
            report("skipped", why, "", f"voice {similar:.2f}")
            return None, [], False, None
    # Who spoke is told while Parakeet transcribes, in its own process.
    # Its reply is read even if that fails, or the next segment would get it.
    transcribe.send(audio if before is None else np.concatenate([before, audio]))
    try:
        similar, c50 = listener(audio, similar)
        if on_voice is not None:
            on_voice(similar, c50)
    finally:
        whole, all_words = transcribe.receive()
    if before is not None and not all_words:
        # Failed, or too long for one pass, which leaves out the words'
        # timing: the segment alone, then. After a failure, add() appends
        # its text rather than ask again for the pass that failed.
        log("  no word timing for the joined pass: judged alone")
        failed = not whole
        text, words, hold, _ = judge(
            audio,
            ended,
            transcribe,
            listener,
            identifier,
            vocabulary,
            report,
            unfinished=unfinished,
            live=True,  # the voice gate passed already, if it ran
        )
        appended = failed and text and not is_command(text)
        return text, words, hold, ("", []) if appended else None
    # The segment's own words, on its own clock: those mostly after the
    # audio before, as a word can start a frame or two early.
    cut = 0 if before is None else len(before) * 1000 // RATE
    words = [
        {**w, "t0": max(0, w["t0"] - cut), "t1": max(0, w["t1"] - cut)}
        for w in all_words
        if w["t0"] + w["t1"] >= 2 * cut
    ]
    text = whole if before is None else " ".join(w["text"] for w in words)
    revised = None if before is None else (whole, all_words)
    p = [w["p"] for w in all_words if "p" in w]
    # Every word's confidence, whatever the verdict, so any rule can be tried
    # on the log; with what it continues, those words' too.
    # "p min": each word's least sure token. Lines before 2026-12-03 say
    # "p" and hold the mean of its tokens, which runs higher; don't compare
    # the two.
    joined = "" if before is None else f" with {len(all_words) - len(words)} before"
    head = f"{seconds:.1f}s {ended} -> {time.monotonic() - started:.2f}s p min{joined} [{' '.join(f'{x:.2f}' for x in p)}]"
    if not text:  # noise, or a cough after what it joins
        return "", words, False, None
    found = WORD.findall(whole)  # so "820, 20." has none
    count = len(found)
    ranked = sorted(p) or [1.0]
    weakest = ranked[: max(1, len(ranked) // 3)]
    top, third = ranked[-1], sum(weakest) / len(weakest)
    unsure = []
    if top < MIN_TOP:
        unsure.append(f"top {top:.2f}")
    if third < MIN_THIRD:
        unsure.append(f"weakest third {third:.2f}")
    scores = f"top {top:.2f} weakest third {third:.2f}, "
    scores += ("" if similar is None else f"voice {similar:.2f} ") + f"C50 {c50:.0f}"

    def verdict(kind, why, result):
        # Only typed text, the user's English, is logged as it is, ending
        # " type: 'text'" for dictation-replacements; the rest as a hash.
        # The segment's own words only: what it continues was logged.
        said = f"type: {text!r}" if kind == "typed" else digest(text)
        log(f"{head} {kind}, {why}, {scores}, {said}")
        report(kind, why, text, scores)
        return result

    def skip(why, result):
        # Up to MAX_SEGMENT, as one segment held through the pauses would be.
        if unfinished and len(audio) < MAX_SEGMENT * FRAME:
            # Clearly another language, it won't turn English with what
            # follows, and held it would keep the worker on it: skipped as
            # finished text would be, and what follows is judged on its own.
            if lang := foreign(whole, identifier, vocabulary):
                return verdict("skipped", f"{why}, clearly not English, {lang}", result)
            return verdict("held", f"unfinished, {why}", ("", words, True, None))
        return verdict("skipped", why, result)

    other = []
    if similar is not None and similar < MIN_VOICE and settings["voiceProfile"]:
        other.append(f"voice profile {similar:.2f}")
    if c50 < MIN_C50:
        other.append(f"echo C50 {c50:.0f}")
    if other:  # another voice: ends the utterance, as a drop does
        return verdict("skipped", ", ".join(other), (None, words, False, None))
    # Commands are what the segment says alone; after what it joins, only
    # "send it" is one, as "make it faster" is not.
    if SEND.match(text) or (before is None and is_command(text)):
        return verdict("typed", "command", (text, words, False, None))
    if unsure:
        return skip("confidence " + ", ".join(unsure), ("", words, False, None))
    if count == 1 and found[0].lower() in LONE_WORDS:
        return verdict("typed", "lone word listed", (text, words, False, revised))
    if count == 1:
        return verdict("held", "one word", ("", words, True, None))
    if count < MIN_WORDS:
        return skip("too short", ("", words, False, None))
    english, why = is_english(whole, identifier, vocabulary)
    if not english:
        return skip(f"not English, {why}", (None, words, False, None))
    return verdict("typed", why, (text, words, False, revised))


def is_command(text):
    """Whether the text, said alone, is a command."""
    return bool(
        SEND.match(text)
        or CLEAR.match(text)
        or (voice and any(c.match(text) for c in PLAYBACK))
    )


def held(words, pauses):
    """Each pause Smart Turn held, as seconds, its probability and the words
    before it, out of how many: "1.2s 0.01 after 2/7"."""
    out, rest = [], list(pauses)
    for i, w in enumerate(words):
        while rest and rest[0][0] < w["t0"]:
            _, seconds, p = rest.pop(0)
            out.append(f"{seconds:.1f}s {p:.2f} after {i}/{len(words)}")
    return ", ".join(out)


class Segment(typing.NamedTuple):
    """Speech the capture loop cut out, for the worker to judge."""

    audio: np.ndarray
    start: int  # where its speech started, on the segment clock (frames)
    end: int  # where it ended
    joined: bool  # its speech began before the last one's commit
    unfinished: bool  # Smart Turn said the speaker isn't done
    ended: str  # what ended it, for the log
    pauses: list  # the pauses Smart Turn held, see held()
    probe: int | None  # the live voice check's generation
    barged: tuple | None  # the reading it held, see Speaker.hold()
    live: bool  # the live voice check matched it to the profile


# The capture loop's events, in the order heard: a Segment, or COMMIT.
COMMIT = object()
segments = queue.Queue()


def worker(probe):
    # Loaded here rather than at start, so the microphone is open meanwhile:
    # langid alone takes about 2 s to unpickle its model. The worker loads
    # Parakeet in its own process meanwhile.
    transcribe = Parakeet()
    transcribe.start()
    listener = Listener()
    if probe is not None:
        probe.attach(listener)
    identifier = langid.langid.LanguageIdentifier.from_modelstring(
        langid.langid.model, norm_probs=True
    )
    identifier.set_languages(LANGUAGES)
    with open(args.words, encoding="latin-1") as f:
        vocabulary = {line.strip().lower() for line in f}
    transcribe.wait()  # a worker that can't load fails the unit now
    utterance = Utterance()
    last_end = None
    # A lone word's, or unfinished text's, Segment, held back, and the
    # keypress token when it was.
    lone = lone_keys = None
    while True:
        segment = segments.get()
        if segment is COMMIT:
            if lone is not None and lone.unfinished:
                # Nothing followed to judge it with.
                log("  held unfinished text dropped at the commit")
                lone = None
            elif lone is not None:  # what follows comes after the commit
                lone = lone._replace(joined=False)
            try:
                utterance.commit()
            except Exception as e:
                log(f"commit failed: {e}")
                utterance = Utterance()
            # Left open, a dictation is continued only after CONTINUE's rules.
            utterance.committed = True
            global commits_queued
            with commits_lock:
                commits_queued -= 1
            segments.task_done()
            continue
        ended = segment.ended
        # The gap tells a turn cut too early, and spoken on at once, from a new one.
        if last_end is not None:
            ended += f", after {(segment.start - last_end) * FRAME / RATE:.1f}s"
        last_end = segment.end
        barged = segment.barged
        onset = None  # the segment's own audio, if a lone word goes in front
        # A lone word held back goes in front, to be judged with what follows.
        if lone is not None:
            # Unfinished text, only before its commit (it is dropped then):
            # after it, its words would weigh on what follows.
            if (
                segment.joined
                if lone.unfinished
                else segment.start - lone.end <= CONTINUE
            ) and (not args.keypresses or keypresses() == lone_keys):
                shift = len(lone.audio) * 1000 // RATE
                onset = segment.audio
                segment = segment._replace(
                    audio=np.concatenate([lone.audio, segment.audio]),
                    start=lone.start,
                    joined=lone.joined,
                    unfinished=segment.unfinished or lone.unfinished,
                    pauses=[(at + shift, s, p) for at, s, p in segment.pauses],
                    live=lone.live or segment.live,
                )
                ended += ", with the held text"
            lone = None
        audio, start, end = segment.audio, segment.start, segment.end
        # Without a verdict, the segment was dropped for another recorder,
        # had no text, or failed.
        note = {"seconds": round(len(audio) / RATE, 2), "ended": ended, "verdict": None}

        def confirm(similar, c50):
            nonlocal barged
            if segment.probe is not None and barged is None:
                if onset is not None:
                    # The joined audio's score says nothing of this onset.
                    if not probe.can_hold(segment.probe):
                        return
                    try:
                        similar, c50 = listener(onset)
                    except Exception as e:  # the transcription still counts
                        log(f"  voice check of the onset failed: {e}")
                        return
                barged = probe.confirm(segment.probe, similar, c50)

        def report(verdict, why, text, scores):
            note.update(verdict=verdict, reason=why, text=text, scores=scores)
            # Typed text is on screen already; only what wasn't typed, to
            # tell why.
            if verdict != "typed":
                notify_segment(f"{verdict.capitalize()}: {why}", text)
            if (
                verdict == "skipped"
                and voice
                and not why.startswith(("voice profile", "echo"))
            ):
                if (args.file and args.coordinator_thread) or (
                    settings["autoSend"] and voice.target(sway_nodes()) is not None
                ):
                    voice.speaker.cue(WARN_NOTES)

        judged = False
        try:
            try:
                joins = utterance.joins(start, segment.joined)
                text, words, hold, revised = judge(
                    audio,
                    ended,
                    transcribe,
                    listener,
                    identifier,
                    vocabulary,
                    report,
                    utterance.audio if joins else None,
                    segment.unfinished,
                    live=segment.live,
                    on_voice=confirm,
                )
            finally:
                keep_segment(audio, note)
            judged = True
            if segment.pauses:
                log(f"  held: {held(words, segment.pauses)}")
            if barged and voice:
                said = " ".join(w["text"] for w in words)
                # Not the user speaking to it: read on. "Slower" and the
                # like resume it themselves, in Utterance.add().
                if text is None or BACKCHANNEL.match(said) or not said.strip():
                    if voice.speaker.resume(barged) and text:
                        text = ""  # a backchannel is not sent
                    hold = False
                elif hold or not text:  # a lone word, or unsure text, is not sent
                    voice.speaker.resume(barged)
            if hold:
                # A lone word waits as long as ever (CONTINUE).
                lone = segment._replace(
                    unfinished=segment.unfinished and len(words) > 1
                )
                lone_keys = keypresses() if args.keypresses else None
            elif text is None:
                # Ends the utterance: what follows starts anew, and what is
                # open still goes at the commit.
                utterance.closed = True
            elif text:
                utterance.add(
                    audio,
                    text,
                    words,
                    start,
                    end,
                    transcribe,
                    barged[2] if barged else None,
                    revised,
                )
        except Exception as e:  # keep listening; the next segment retries
            log(f"segment failed: {e}")
            # What was said before it still goes at the commit.
            utterance.closed = True
            if barged and voice and not judged:
                # No verdict to cut the reading for: read on.
                voice.speaker.resume(barged)
        if barged and voice and lone is None:
            # Typed elsewhere, or dropped: the reading it cut is not wanted.
            # A lone word held is judged with what follows instead.
            voice.speaker.drop_held(barged)
        segments.task_done()


class Vad:
    def __init__(self, path):
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 1
        opts.inter_op_num_threads = 1
        self.session = ort.InferenceSession(
            path, opts, providers=["CPUExecutionProvider"]
        )
        self.sr = np.array(RATE, dtype=np.int64)
        self.reset()

    def reset(self):
        self.state = np.zeros((2, 1, 128), dtype=np.float32)
        self.context = np.zeros((1, CONTEXT), dtype=np.float32)

    def __call__(self, frame):
        x = np.concatenate([self.context, frame[None, :] / np.float32(32768)], axis=1)
        out, self.state = self.session.run(
            None, {"input": x, "state": self.state, "sr": self.sr}
        )
        self.context = x[:, -CONTEXT:]
        return float(out[0][0])


def mel_filters():
    """Whisper's 80 mel filters over a 400-point FFT's 201 bins: Slaney's mel
    scale, each triangle scaled to equal area."""

    def to_mel(hz):
        hz = np.maximum(hz, 1e-10)
        return np.where(
            hz < 1000, 3 * hz / 200, 15 + np.log(hz / 1000) * 27 / np.log(6.4)
        )

    def to_hz(mel):
        return np.where(
            mel < 15, 200 * mel / 3, 1000 * np.exp(np.log(6.4) * (mel - 15) / 27)
        )

    edges = to_hz(np.linspace(to_mel(0.0), to_mel(RATE / 2), 82))
    slopes = edges[None, :] - np.linspace(0, RATE / 2, 201)[:, None]
    width = np.diff(edges)
    rising, falling = -slopes[:, :-2] / width[:-1], slopes[:, 2:] / width[1:]
    return np.maximum(0, np.minimum(rising, falling)) * (2 / (edges[2:] - edges[:-2]))


MEL_FILTERS = mel_filters()
HANN = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(400) / 400)


def log_mel(x):
    """Whisper's log-mel features of samples x, (80, frames)."""
    x = np.pad(x, 200, mode="reflect")
    # 25 ms frames every 10 ms; Whisper drops the last.
    windows = np.lib.stride_tricks.sliding_window_view(x, 400)[::160][:-1]
    power = np.abs(np.fft.rfft(windows * HANN)) ** 2
    spec = np.log10(np.maximum(power @ MEL_FILTERS, 1e-10))
    return ((np.maximum(spec, spec.max() - 8) + 4) / 4).T


class SmartTurn:
    """Smart Turn v3: whether the speaker has finished, from the audio alone.

    It takes what transformers' WhisperFeatureExtractor makes of the last
    TURN_SECONDS, zeros in front when shorter; this is that in numpy, which
    matched it to within 3e-6 on a test recording. 85 ms a call on one thread.
    """

    def __init__(self, path):
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 1
        opts.inter_op_num_threads = 1
        self.session = ort.InferenceSession(
            path, opts, providers=["CPUExecutionProvider"]
        )

    def features(self, audio):
        n = TURN_SECONDS * RATE
        x = audio[-n:].astype(np.float64) / 32768
        x = np.pad(x, (n - len(x), 0))
        x = (x - x.mean()) / np.sqrt(x.var() + 1e-7)
        return log_mel(x)[None].astype(np.float32)

    def __call__(self, audio):
        """The probability that the turn in this audio is over."""
        out = self.session.run(None, {"input_features": self.features(audio)})
        return float(out[0][0][0])


class Segmenter:
    """Cuts speech into segments at the ends of turns and queues them."""

    def __init__(self, vad, turn, probe=None):
        self.vad = vad
        self.turn = turn
        self.probe = probe
        self.floor = None  # noise floor in dBFS: falls at once, rises slowly
        self.count = 0  # frames fed so far, the clock segments are stamped with
        self.recent = collections.deque(maxlen=TURN_SECONDS * RATE // FRAME)
        self.reset()

    def reset(self):
        self.history = []  # the last PREROLL frames, kept while idle
        self.current = None  # frames of the open segment
        self.speech = self.silence = 0
        self.done = None  # Smart Turn's answer for the current pause
        self.pauses = []  # (ms into the segment, seconds, Smart Turn's answer)
        self.warm = False  # whether the VAD has seen every frame since a reset
        self.joined = False  # whether it opened before the last one's commit

    @property
    def idle(self):
        return self.current is None

    def feed(self, frame):
        global commit_at, commits_queued
        self.count += 1
        self.recent.append(frame)
        if self.idle:
            # Due before this frame's speech, which then can't put it off.
            if commit_at is not None and self.count >= commit_at:
                with commits_lock:
                    commits_queued += 1
                commit_at = None
                segments.put(COMMIT)
            self.listen(frame)
            return
        self.current.append(frame)
        voiced = self.vad(frame) >= STOP
        if voiced:
            if self.done is not None:  # a pause Smart Turn held, for the log
                at = (len(self.current) - 1 - self.silence) * FRAME * 1000 // RATE
                self.pauses.append((at, self.silence * FRAME / RATE, self.done))
            self.speech += 1
            self.silence = 0
            self.done = None
        else:
            self.silence += 1
        if self.probe is not None:
            self.probe.push(frame, voiced)
        if self.silence == TURN_CHECK and self.speech >= self.min_speech():
            # On the capture thread: the pipe holds the audio meanwhile.
            # Speech that went on within the last one's commit hold is
            # judged with it, as one turn.
            heard = self.recent if self.joined else self.current
            self.done = self.turn(np.concatenate(heard))
        if self.done is not None and self.done >= TURN_DONE:
            self.end(f"turn {self.done:.2f}")
        elif self.done is not None and self.silence >= UNFINISHED:
            self.end(f"unfinished, turn {self.done:.2f}", unfinished=True)
        elif self.silence >= UNFINISHED or (
            # A click in the hold: over at once, rather than hold the commit.
            self.joined
            and self.silence >= TURN_CHECK
            and self.speech < self.min_speech()
        ):
            # Too short to ask Smart Turn: noise, dropped, or a click, which
            # re-arms the commit it put off.
            self.end("timeout, turn unasked")
        elif len(self.current) >= MAX_SEGMENT:
            self.end("max segment")

    def min_speech(self):
        return MIN_JOINED_SPEECH if self.joined else MIN_SPEECH

    def end(self, ended, unfinished=False):
        global commit_at
        end = self.count - self.silence
        probe_generation, barged = self.probe.stop() if self.probe else (None, None)
        # Speech too short to judge (noise) re-arms the commit it put off, or
        # that would wait on a segment that never comes.
        if self.speech >= MIN_SPEECH or self.joined:
            commit_at = self.count + COMMIT_SILENCE
        if self.speech >= self.min_speech():
            segments.put(
                Segment(
                    np.concatenate(self.current),
                    self.count - len(self.current),
                    end,
                    self.joined,
                    unfinished,
                    ended,
                    self.pauses,
                    probe_generation,
                    barged,
                    self.probe is not None and self.probe.matched_now(),
                )
            )
        self.reset()
        emit("listening")

    def listen(self, frame):
        """Wait for speech, waking the VAD only for sound over the noise floor."""
        global commit_at
        rms = np.sqrt(np.mean((frame / np.float32(32768)) ** 2))
        level = 20 * np.log10(max(rms, 1e-5))
        self.floor = level if self.floor is None else min(level, self.floor + 0.05)
        self.history = (self.history + [frame])[-PREROLL:]
        if level < self.floor + GATE:
            self.warm = False
            return
        if not self.warm:
            # Replay the pre-roll, so the VAD's state has caught up by now
            # and a quiet first sound is still in the segment.
            self.vad.reset()
            for f in self.history[:-1]:
                self.vad(f)
            self.warm = True
        if self.vad(frame) >= START:
            self.current, self.speech, self.silence = list(self.history), 1, 0
            # Recording first: replies wait on one or the other throughout.
            emit("recording")
            if not args.file:
                pipewire.refresh()
            if self.probe is not None:
                self.probe.start(self.current)
            self.joined = commit_at is not None
            if self.joined:
                log("  speech before the commit: put off")
                commit_at = None


def file_frames(path):
    with wave.open(path) as w:
        assert w.getframerate() == RATE and w.getnchannels() == 1
        pcm = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16)
    for i in range(0, len(pcm) - FRAME + 1, FRAME):
        yield pcm[i : i + FRAME]
    # Trailing silence, so the last segment closes and commits, with room for
    # the VAD to hear speech a little into it.
    yield from [np.zeros(FRAME, dtype=np.int16)] * (
        UNFINISHED + COMMIT_SILENCE + frames(0.5)
    )


class Unplugged(Exception):
    pass


def microphone_frames(segmenter):
    """Frames from the microphone, until the charger is pulled.

    Wakes a few times a second and takes everything the pipe holds, rather
    than a blocking read that would wake on every PipeWire cycle. A 1 MiB pipe
    holds 32 s of audio, so even a stalled loop drops nothing.
    """
    rec = subprocess.Popen(
        [
            "pw-record",
            # Bare samples: without it stdout gets a container format,
            # which reads as loud noise when taken for s16.
            "--raw",
            "--rate",
            str(RATE),
            "--channels",
            "1",
            "--format",
            "s16",
            "--properties",
            f"{{ node.name = {NODE_NAME} }}",
            "-",
        ],
        stdout=subprocess.PIPE,
    )
    try:
        fd = rec.stdout.fileno()
        fcntl.fcntl(fd, fcntl.F_SETPIPE_SZ, 1 << 20)
        emit("listening")
        pending = b""
        mains, checked = on_mains(), time.monotonic()
        while True:
            # A drop from mains to battery, not battery as such: started on
            # battery, it keeps going. Once a second, not on every read.
            if time.monotonic() - checked >= 1:
                mains, was, checked = on_mains(), mains, time.monotonic()
                if was and not mains:
                    raise Unplugged
            # Check often enough to duck when speech starts and to commit on time.
            idle = segmenter.idle and commit_at is None and not speaking
            time.sleep(IDLE_POLL if idle else ACTIVE_POLL)
            data = os.read(fd, 1 << 20)
            if not data:
                raise RuntimeError("pw-record exited")
            pending += data
            n = len(pending) // (FRAME * 2)
            pcm = np.frombuffer(pending[: n * FRAME * 2], dtype=np.int16)
            pending = pending[n * FRAME * 2 :]
            yield from pcm.reshape(n, FRAME)
    finally:
        rec.terminate()
        rec.wait()


def worker_died(failure):
    """Exit when the worker dies, which would leave it listening to no end."""
    threading.__excepthook__(failure)
    os._exit(1)  # a failure, so systemd starts it again


voice = None


if __name__ == "__main__":
    # systemd stops it with SIGTERM; exit through the finally above.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    threading.excepthook = worker_died
    if args.coordinator_project and args.tts and args.t3_token:
        voice = Voice()
    probe = None if args.file else VoiceProbe(voice.speaker if voice else None)
    threading.Thread(target=worker, args=(probe,), daemon=True).start()
    segmenter = Segmenter(Vad(args.vad), SmartTurn(args.turn), probe)
    if args.file:
        for frame in file_frames(args.file):
            segmenter.feed(frame)
        segments.join()
        if voice:
            voice.wait()
    else:
        try:
            for frame in microphone_frames(segmenter):
                segmenter.feed(frame)
        except Unplugged:
            log("charger unplugged: stopping")
