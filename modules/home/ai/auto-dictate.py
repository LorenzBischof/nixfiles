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
--language-probe scores, from Parakeet's encoder output, how English a
segment sounds (see LanguageProbe), for the log only: no verdict uses it.
A lone word other than LONE_WORDS is held and judged with what follows, as
is a segment Smart Turn said is unfinished that can't be typed alone yet,
unless it is clearly not English (MAX_ENGLISH): held, the user's German
would be transcribed again with each segment that follows it.

Only typed text, the user's English, is logged as it is, for
dictation-replacements; any other as digest(). A live segment not typed gets
a notification saying why. The first live probe match with the voice profile
shows a silent notification while the segment is still open.

A segment that follows a typed one within CONTINUE, into the same window with
no key pressed in between (--keypresses), continues its utterance: its text
is typed after what is on screen, which is never rewritten, and in a T3
thread talked to joins the message. One whose speech began before the
commit was due is transcribed and judged together with its turn so far, so
a short "…, too" passes as part of the sentence; only its own words are
typed. Each segment goes through Parakeet once. Cleanup (voxtype-text with
voxtype's config: fillers, replacements, "scratch that") runs on each
segment's text. A closing "send it" presses Enter at once; while the bar's
"autoSubmit" is on, the commit presses it.

Parakeet runs in voxtype's GGUF worker, loaded once: `voxtype transcribe`
would load the model for every segment. A worker thread transcribes while
capture carries on.

--segments keeps each segment's audio and a JSON note, for labelling, while
the bar's "keepSegments" is on; files older than KEEP_DAYS are deleted.

With --coordinator-project, the T3 threads T3 shows are talked to rather
than dictated into, and that project's replies are read aloud: see Voice.
With --file, --coordinator-thread names the thread and --dry-run logs what
would be read aloud.

While the --phone-link file exists, the call is heard rather than the microphone, and
replies and cues go into it. Everything said goes to the latest coordinator
thread (with --linked-coordinator, on the linked machine), nothing is typed,
and the bar's switches in PHONE_SWITCHES are overridden.
When --local-dictation is set, the microphone opens only while that directory
exists, independently of whether the call is enabled.

The bar's switches (SWITCHES) are read from --settings each time one is used.
It runs as a Type=notify user unit whose status, shown in the bar, is
"listening", "recording" or "speaking". Unplugging the charger stops it.

Usage: auto-dictate VAD_ONNX TURN_ONNX SPEAKER_ONNX ECHO_ONNX GGUF_WORKER
                    MODEL WORDS VOXTYPE_TEXT VOXTYPE_CONFIG [--file WAV]
                    [--dry-run] [--keypresses FILE] [--segments DIR]
                    [--profile DIR] [--coordinator-project NAME
                    --tts DIR --t3-token FILE] [--coordinator-thread ID]
                    [--settings FILE] [--language-probe FILE]
                    [--phone-link FILE --local-dictation DIR]

SPEAKER_ONNX is TitaNet-small as sherpa-onnx exports it, ECHO_ONNX Brouhaha
exported by brouhaha-export.py. MODEL is a file name in voxtype's model
directory, WORDS an English word list, one word per line.
"""

import argparse
import atexit
import collections
import concurrent.futures
import fcntl
import hashlib
import json
import math
import os
import queue
import re
import select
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
from num2words import num2words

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
# 0.5 s minimum avoids; speech within it puts the commit off and is judged
# with the turn it continues. 1.2 s after a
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
# What a segment is judged with, at most: segments before it in its turn
# that come to more are left out.
MAX_CONTEXT = frames(30)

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
# Said alone in a T3 thread talked to: sends nothing, and the next message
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
# Other apps' playback while a reply is read: about 18 dB down, faded in dB
# over OTHERS_FADE and back over OTHERS_RELEASE, which starts only once no
# reply has played for OTHERS_HOLD, so the gap between two replies, or a
# barge-in that resumes, doesn't swell the music in between.
OTHERS_GAIN = 0.126
OTHERS_FADE = 0.25
OTHERS_RELEASE = 0.6
OTHERS_HOLD = 0.5
# Speech lowers them too, from its onset (the VAD opening a segment), before
# and whatever the live voice check decides, wherever it goes, and holds them
# down OTHERS_SPEECH_HOLD after the segment ends: long enough for the next
# sentence's onset, so speaking on doesn't swell the music.
OTHERS_SPEECH_HOLD = 1.5
OTHERS_POLL = 0.5  # seconds between looks for new streams while held down
# A thread's statuses while a turn runs, which a message can restart.
RUNNING = ("preparing", "queued", "starting", "running")
POLL_RUNNING = 0.3  # seconds between reads of the thread while it works...
POLL_IDLE = 2.0  # ...and otherwise, for what a finished background task adds
# The warning: a message failed to send, or in a T3 thread talked to the
# user's speech, close by, was skipped (unsure, too short, not English).
# Speech skipped as another voice or far off gets nothing: mostly others and
# the room. As short and soft as the sent chime, told apart from it by its
# notes alone: two low ones falling a minor third (G4, E-flat 4), below the
# sent chime's rising 660 and 880 Hz. TODO: chosen by guess 2026-12-13, not
# yet by ear.
WARN_NOTES = (392, 311)
# "Clear context": three notes falling, the last lower than any other cue's.
CLEAR_NOTES = (784, 587, 392)
HEARD_WORDS = 12  # words of a cut-off reply quoted in the next message
# The last line of every message voice mode sends. It tells the thread a
# message was spoken rather than typed, which T3's own note doesn't: that
# says only that it came through T3's tools, as messages other threads send
# do too. Only replies to a message with it are read aloud.
SPOKEN = "[spoken]"
# Put before SPOKEN when replies waited, unheard, while the user spoke on
# and sent another message (Voice.send).
UNHEARD = "[not read aloud: your last replies came while I was speaking]"
# A segment that cut the reading off but turns out not to be the user
# speaking to it (another voice, noise, or only this) lets the reading go on
# from the sentence it cut, as LiveKit resumes a false interruption.
BACKCHANNEL = re.compile(
    r"^\s*(?:m+-?h+m*|h+m+|mm+|uh-huh|yeah|yep|right|okay|ok|sure|got it|i see|ah|oh)[.!,]?\s*$",
    re.IGNORECASE,
)
HELD_MAX = 40  # seconds a cut-off reading waits to be resumed before it is dropped
# Said alone in a coordinator thread, these act on the reading rather than
# being sent: stop it, or read the last reply again.
STOP_READING = re.compile(
    r"^\s*(?:stop|quiet|be quiet|shush|stop (?:talking|reading))[.!]?\s*$",
    re.IGNORECASE,
)
REPEAT = re.compile(
    r"^\s*(?:repeat(?: that| it)?|say (?:that|it) again|come again|what did you say)[.!?]?\s*$",
    re.IGNORECASE,
)
PLAYBACK = (STOP_READING, REPEAT)
# Kokoro's default speed; the bar's slider sets it (voiceSpeed). 1.21 read too
# fast (2026-12-14). Its length doesn't scale with 1/speed: on a 39-word reply
# 1.21, 1.1, 1.05 and 1.0 made 207, 193, 188 and 182 words a minute.
PACE = 1.1
# Other apps' streams lowered right now, to restore after a crash.
DUCKED_FILE = (
    Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
    / "auto-dictate/ducked.json"
)
# Silence played first to a Bluetooth sink, which wakes from suspend only
# once audio comes and so lost a reply's first words (2026-12-10).
BLUETOOTH_LEAD = 0.5
# Default silence between two sentences of a reply; the bar's slider sets it
# (sentencePause). Each sentence is made on its own, and Kokoro leaves only
# about 0.13 s around one (2026-12-14), so they ran together. Pauses between
# phrases closed the gap in comprehension between synthetic and natural speech
# (Edinburgh, Speech Prosody 2016).
SENTENCE_PAUSE = 0.45
# Silence before a message that follows another, so it doesn't sound like
# more of it; a reading stays open this long (close_if_played) for one that
# comes in that time.
REPLY_PAUSE = 2
# Replies and cues are made louder in a noisy room, by up to the bar's
# slider (noiseBoost, its default NOISE_BOOST dB) and no more than the
# volume the user keeps: at 30% of the sink's volume, 30% of the slider. How
# loud the room is comes from the microphone level while idle:
# AMBIENT_PERCENTILE of the last AMBIENT_WINDOW's frames of it, which a cough
# or a quiet moment doesn't move. It assumes what plays doesn't reach the
# microphone, as with a headset: from loudspeakers it would count as noise.
# From QUIET_ROOM dBFS up, each dB of noise adds NOISE_SLOPE dB.
# QUIET_ROOM and NOISE_SLOPE are guesses (2026-12-14), not yet measured on the
# user's microphone: the log shows the room's level beside each boost, to
# tune them by.
NOISE_BOOST = 6.0
AMBIENT_WINDOW = frames(10)
AMBIENT_MIN = frames(2)  # less than this heard and the room is not known
AMBIENT_PERCENTILE = 20
QUIET_ROOM = -50
NOISE_SLOPE = 0.5
LIMIT_KNEE = 0.5  # samples this loud, after the boost, are left as they are
SINK_CACHE = 2.0  # seconds the sink's volume is remembered for

NODE_NAME = "auto-dictate"
# The phone link's virtual devices (phone-link.nix): the call's audio as a
# source, and the sink whose audio goes into the call.
PHONE_SOURCE = "phone-link-in.source"
PHONE_SINK = "phone-link-out"


def phone_target(node):
    """pw-record's or pw-play's arguments for the node, on the phone."""
    return ["--target", node] if phone else []


def phone_props():
    """The stream properties that go with phone_target(): a stream whose
    node is missing fails rather than being linked to, or moved to, the
    laptop's own device."""
    return " node.dont-fallback = true node.dont-move = true" if phone else ""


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
p.add_argument(
    "--coordinator-project", help="T3 project whose threads' replies are read aloud"
)
p.add_argument(
    "--linked-coordinator",
    action="store_true",
    help="on the phone link, talk to the coordinator on a linked T3 environment",
)
p.add_argument("--tts", help="directory of the Kokoro model that reads replies")
p.add_argument("--t3-token", help="file t3-voice-login saved the T3 login in")
p.add_argument(
    "--coordinator-thread", help="with --file: T3 thread to send each segment to"
)
p.add_argument("--settings", help="JSON file of the bar's switches")
p.add_argument(
    "--language-probe", help="JSON linear probe on Parakeet's encoder output"
)
p.add_argument("--phone-link", help="file there while the phone's call is to be heard")
p.add_argument("--local-dictation", help="directory there while the laptop mic is on")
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
    "voiceSpeed": PACE,
    "sentencePause": SENTENCE_PAUSE,
    "noiseBoost": NOISE_BOOST,
}
# The numeric settings' limits, as the bar's sliders have them
# (AutoDictateMenu.qml); a value outside them in the file is brought inside.
LIMITS = {
    "voiceSpeed": (0.7, 1.5),
    "sentencePause": (0.0, 1.0),
    "noiseBoost": (0.0, 12.0),
}
# The switches as the phone link has them, whatever the bar says: nobody
# watches the laptop's screen.
PHONE_SWITCHES = {
    "autoSend": True,
    "readAloud": True,
    "soundCues": True,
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
        if phone and key in PHONE_SWITCHES:
            return PHONE_SWITCHES[key]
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
        if isinstance(default, float):
            # JSON writes 1.0 as 1.
            if isinstance(value, bool) or not isinstance(value, (int, float)):
                return default
            try:
                value = float(value)  # too big a whole number overflows
            except OverflowError:
                return default
            if not math.isfinite(value):
                return default
            low, high = LIMITS[key]
            return min(max(value, low), high)
        return value if type(value) is type(default) else default


# Whether the phone's call is heard rather than the microphone; set by the
# capture loop, see phone_linked().
phone = False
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


def user_speaking():
    """Whether a segment is open, or its commit waits on whether the user
    goes on."""
    return recording or commit_at is not None or commits_queued


def set_speaking(on):
    global speaking
    with status_lock:
        speaking = on
    if state is not None:  # not before the microphone is open
        emit()


class Ambient:
    """How loud the room is, in dBFS: the AMBIENT_PERCENTILE of the last
    AMBIENT_WINDOW frames of microphone level heard while idle, which may be
    older than that when much of the time since was dictation."""

    def __init__(self):
        self.lock = threading.Lock()
        self.levels = collections.deque(maxlen=AMBIENT_WINDOW)

    def add(self, level):
        with self.lock:
            self.levels.append(level)

    def clear(self):
        with self.lock:
            self.levels.clear()

    def level(self):
        """The room's level, or None before enough of it was heard."""
        with self.lock:
            if len(self.levels) < AMBIENT_MIN:
                return None
            return float(np.percentile(self.levels, AMBIENT_PERCENTILE))


ambient = Ambient()


sink_cache = (float("-inf"), None)  # when it was read, and what it was
sink_lock = threading.Lock()


def sink_volume():
    """The default sink's volume as the user sets it, 1.0 being full; 0 when
    muted, None if it can't be told. Remembered for SINK_CACHE: it is asked
    before every sentence and chime, and the send waits on the chime."""
    global sink_cache
    with sink_lock:  # one reads it, the rest take what it found
        now = time.monotonic()
        if now - sink_cache[0] < SINK_CACHE:
            return sink_cache[1]
        volume = read_sink_volume()
        sink_cache = (now, volume)
        return volume


def read_sink_volume():
    try:
        out = subprocess.run(
            ["wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@"],
            capture_output=True,
            text=True,
            timeout=0.5,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    m = re.match(r"Volume: (\d+(?:\.\d+)?)", out)
    if not m:
        return None
    return 0.0 if "[MUTED]" in out else float(m[1])


def noise_boost():
    """(dB to play louder by, the room's level or None). Nothing on the
    phone, where the call is heard, not the room, when the slider is at 0, or
    when the sink's volume can't be told or is muted."""
    top = settings["noiseBoost"]
    room = ambient.level()
    if phone or top <= 0 or room is None:
        return 0.0, room
    want = (room - QUIET_ROOM) * NOISE_SLOPE
    if want <= 0:  # a quiet room: the sink isn't asked
        return 0.0, room
    volume = sink_volume()
    if not volume:
        return 0.0, room
    return min(want, top * min(volume, 1.0)), room


def louder(samples, db):
    """Samples (floats, -1 to 1) raised by db. Above LIMIT_KNEE they are
    squeezed softly toward full scale rather than clipped, which also makes
    speech carry better over noise; below it they are only raised. No sample
    ends up quieter than it was."""
    if db <= 0:
        return samples
    x = samples * np.float32(10 ** (db / 20))
    over = np.maximum(np.abs(x) - LIMIT_KNEE, 0)
    squeezed = LIMIT_KNEE + (1 - LIMIT_KNEE) * np.tanh(over / (1 - LIMIT_KNEE))
    boosted = np.where(over > 0, np.sign(x) * squeezed, x)
    # Never below what was there: near full scale a small boost would
    # otherwise squeeze the peaks under their own level.
    return np.where(np.abs(boosted) > np.abs(samples), boosted, samples).astype(
        np.float32
    )


class VoiceProbe:
    """Check whether an open segment sounds like the user speaking nearby.

    Check a growing prefix with preroll until a match or the voiced-audio
    deadline. In voice mode, lower the reply's volume while checking and hold
    that reply on a profile match. Every segment lowers other apps
    (`others`) from its start until it ends, whatever the check decides. The
    full segment still decides dictation.
    """

    def __init__(self, speaker, others):
        self.speaker = speaker
        self.others = others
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
            self.others.lower("speech", True)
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
            self.others.lower("speech", False, OTHERS_SPEECH_HOLD)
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
        "microphone": (
            f"{p.get('node.description')} ({port})"
            if port
            else p.get("node.description")
        ),
        "gain_db": round(20 * math.log10(level), 1) if level > 0 else None,
    }


class LanguageProbe:
    """How English a segment sounds, from Parakeet's encoder output averaged
    over time: a linear score, English above zero and German below, logged
    beside Parakeet's confidence to compare the two. No verdict uses it.

    The file is JSON: "model", the voxtype model it was fitted on, which
    must be MODEL, "coef" and "intercept", and optionally "mean" and
    "scale", which standardise the features first, and "name". `scorer`,
    the name and the file's hash, goes with every score, so those of
    different probes are never mixed up."""

    def __init__(self, path, model):
        raw = Path(path).read_bytes()
        data = json.loads(raw)
        if data.get("model") != model:
            raise ValueError(f"fitted on {data.get('model')!r}, not {model!r}")
        self.coef = np.asarray(data["coef"], np.float64)
        n = self.coef.shape
        self.mean = np.asarray(data.get("mean", np.zeros(n)), np.float64)
        self.scale = np.asarray(data.get("scale", np.ones(n)), np.float64)
        self.intercept = float(data["intercept"])
        if (
            self.coef.ndim != 1
            or self.mean.shape != n
            or self.scale.shape != n
            or not np.isfinite(
                [*self.coef, *self.mean, *self.scale, self.intercept]
            ).all()
            or not self.scale.all()
        ):
            raise ValueError("coef, mean and scale must be finite, of one length")
        name = data.get("name") or Path(path).stem
        self.scorer = f"{name}@{hashlib.sha256(raw).hexdigest()[:8]}"

    def __call__(self, features):
        x = np.asarray(features, np.float64)
        if x.shape != self.coef.shape or not np.isfinite(x).all():
            raise ValueError(f"{x.shape[0] if x.ndim == 1 else x.shape} features")
        return float(self.intercept + self.coef @ ((x - self.mean) / self.scale))


class Parakeet:
    """voxtype's GGUF worker, with the model loaded once and kept.

    Protocol (crates/gguf-worker in voxtype): READY once the model is loaded,
    then per request a u32 sample count and that many f32 samples at 16 kHz
    in, one JSON line out. Returns the text, each word's confidence and, with
    a language probe, its score.
    """

    def __init__(self):
        data = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share"))
        self.config = json.dumps({"model": str(data / "voxtype/models" / args.model)})
        self.proc = None
        self.ready = False
        self.probe = None
        if args.language_probe:
            try:
                self.probe = LanguageProbe(args.language_probe, args.model)
                log(f"language probe {self.probe.scorer}")
            except Exception as e:  # dictation goes on unscored
                log(f"language probe not loaded: {e}")

    def start(self):
        """Start the worker loading the model; wait() waits for it."""
        env = os.environ.copy()
        if self.probe is not None:
            # The mean of the encoder output the decoder already read, in
            # each reply: our patch to the worker and transcribe.cpp.
            env["VOXTYPE_GGUF_ENCODER_MEAN"] = "1"
        self.proc = subprocess.Popen(
            [args.worker, "--engine", "parakeet", "--config-json", self.config],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env,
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
        """The text, its words and, with a probe, (scorer, score), the score
        None where there is none: a pass too long for one window, a worker
        without the patch, or a failure."""
        reply = json.loads(self.proc.stdout.readline() or b"{}")
        if not reply.get("ok"):
            log(f"transcription failed: {reply.get('error', 'worker exited')}")
            # Reaped, so the next request starts a new one rather than
            # writing to this one as it dies.
            self.proc.kill()
            self.proc.wait()
            self.proc = None
            return "", [], None
        return reply["text"].strip(), reply.get("words", []), self.language(reply)

    def language(self, reply):
        if self.probe is None:
            return None
        score = None
        if (features := reply.get("encoder_mean")) is not None:
            try:
                score = self.probe(features)
            except Exception as e:  # the segment is judged all the same
                log(f"  language score failed: {e}")
        return self.probe.scorer, score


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
    may still carry some."""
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


# TODO: Kokoro drops, unsaid, each word its lexicon lacks (see kokoroVoice
# in default.nix). Its words end only at spaces and ,.!?;: so a quote or
# bracket glued to a word is unknown too, and the lexicon has no digits.
# sayable() works around both; drop it once sherpa-onnx normalizes text and
# says unknown words (k2-fsa/sherpa-onnx#4247, open as of 2026-12), keeping
# only the log of words still unsaid.
MONTHS = "January February March April May June July August September October November December".split()
UNSAYABLE = re.compile(r"[^\w\s',.!?;:-]|_")
SAID_WORD = re.compile(r"[\w'-]+")


def number_words(match):
    """A number as it is said: a four-digit one as a year is, 2.0.4 a point
    at a time, 3.10 a digit at a time after the point."""
    text = match.group()
    if text.count(".") > 1:
        return " point ".join(num2words(int(part)) for part in text.split("."))
    whole, _, fraction = text.replace(",", "").partition(".")
    said = num2words(int(whole), to="year" if len(text) == 4 else "cardinal")
    if fraction:
        said += " point " + " ".join(num2words(int(digit)) for digit in fraction)
    return said


def time_words(match):
    """14:05 as "fourteen oh five", 9:00 as "nine o'clock"."""
    hour, minute = int(match[1]), int(match[2])
    if hour > 23 or minute > 59:
        return match.group()
    if minute == 0:
        return f"{num2words(hour)} o'clock"
    return f"{num2words(hour)} {'oh ' if minute < 10 else ''}{num2words(minute)}"


def date_words(match):
    """2026-12-27 as "December twenty-seventh, 2026"."""
    month, day = int(match[2]), int(match[3])
    if not (1 <= month <= 12 and 1 <= day <= 31):
        return match.group()
    return f"{MONTHS[month - 1]} {num2words(day, to='ordinal')}, {match[1]}"


def spelled(word, known):
    """A word as words Kokoro has, or None: an acronym a letter at a time
    ("PRs")."""
    if word.lower() in known:
        return word
    if word.endswith("'s"):  # "repo's" sounds as "repos" does
        stem = word[:-2]
        form = stem + ("es" if re.search(r"(s|x|z|ch|sh)$", stem.lower()) else "s")
        if form.lower() in known:
            return form
    acronym = re.fullmatch(r"([A-Z]{2,5})('?s)?", word)
    if acronym and all(letter.lower() in known for letter in acronym[1]):
        letters = list(acronym[1])
        if acronym[2]:  # "PRs", "PR's": the last letter's possessive
            letters[-1] += "'s"
        return " ".join(letters)
    return None


def sayable(text, known):
    """The text in words Kokoro can say, and the words it would still drop."""
    text = text.replace("’", "'").replace("‘", "'")
    text = re.sub(r"(?<=\d)–(?=\d)", " to ", text)
    text = re.sub(r"\s*[—–]\s*", ", ", text)
    text = text.replace("&", " and ").replace("%", " percent")
    text = re.sub(r"(?<![\d-])(\d{4})-(\d\d)-(\d\d)(?![\d-])", date_words, text)
    text = re.sub(r"(?<![\d.:])(\d{1,2}):(\d\d)(?![\d:])", time_words, text)
    text = re.sub(r"(?<![\w.])[-−](?=\d)", " minus ", text)  # not "1-2"
    text = re.sub(r"(?<![\w.])\.(?=\d)", " point ", text)  # ".5"
    text = re.sub(
        r"\b(\d+)(?:st|nd|rd|th)\b", lambda m: num2words(int(m[1]), to="ordinal"), text
    )
    # Apart from letters too: "k3s" is said "k three s".
    text = re.sub(
        r"(?<!\d)(?:\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+(?:\.\d+)*)(?!\d)",
        lambda m: f" {number_words(m)} ",
        text,
    )
    text = re.sub(r"\s+", " ", UNSAYABLE.sub(" ", text))
    text = re.sub(r" (?=[,.!?;:])", "", text).strip()
    unknown = []

    def word(match):
        token = match.group().strip("'")  # quotation marks, or "users'"
        if token.lower() in known:  # "e-mail" as one word too
            return token
        parts = [part for part in token.split("-") if part]
        said = [spelled(part, known) for part in parts]
        unknown.extend(part for part, words in zip(parts, said) if words is None)
        return " ".join(words or part for part, words in zip(parts, said))

    return re.sub(r" +", " ", SAID_WORD.sub(word, text)).strip(), unknown


SENTENCE = re.compile(r"(?<=[.!?])\s+")
# A reply's first sentence this long is read a clause at a time, so the
# reading starts sooner: 0.6 s rather than 3.0 s on 25 words (2026-12-10).
FIRST_SPLIT_WORDS = 10
CLAUSE = re.compile(r"(?<=[,;:])\s+")


def lead_seconds():
    """The silence to play first: BLUETOOTH_LEAD if the default sink is a
    Bluetooth one. Into the phone's call it never is: the call keeps the
    phone's audio awake."""
    if phone:
        return 0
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


def props_volume(info):
    """The volume in a node's Props, from its pw-dump info, or None."""
    return next(
        (
            props["volume"]
            for props in (info.get("params") or {}).get("Props", [])
            if "volume" in props
        ),
        None,
    )


def app_playback(node):
    """Whether a pw-dump object is an app's playback stream: not
    auto-dictate's own, a filter's (echo-cancel, a loopback: they share a
    link group), a passive or virtual one routing audio along, or a monitor."""
    props = (node.get("info") or {}).get("props") or {}
    return (
        node.get("type") == "PipeWire:Interface:Node"
        and props.get("media.class") == "Stream/Output/Audio"
        and not str(props.get("node.name", "")).startswith(NODE_NAME)
        and not props.get("node.link-group")
        and not any(
            props.get(key) not in (None, False, "false")
            for key in ("node.passive", "node.virtual", "stream.monitor")
        )
    )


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
                return props_volume(info)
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


class OthersDucking:
    """Lowers other apps' playback while a reply is read or the user speaks,
    and restores it after. It sets each stream's Props volume, a gain
    of its own beside the channel volumes the user sets in a mixer, so a
    user's change while they are lowered still holds after it.

    A stream is known by its id, object.serial (which PipeWire doesn't reuse
    while it runs) and name, and written to only while its volume is still
    one set here: one the user or the app changed meanwhile is theirs and is
    left as it is, neither lowered further nor restored. What is lowered is
    kept in DUCKED_FILE, so a restart restores what a crash left lowered."""

    def __init__(self):
        self.lock = threading.Lock()  # held while writing to PipeWire
        self.event = threading.Event()
        # What lowers them now: "reply" while a reply's player is open,
        # "speech" while a segment is open, from its speech onset.
        self.reasons = set()
        self.until = 0.0  # when the release may start
        self.level = 0.0  # dB applied now, from 0 down to that of OTHERS_GAIN
        # serial -> {"id", "name", "base", "expect"}, "expect" being the
        # volumes the stream may have now: the last two set, as a write
        # may not have reached it yet, or may have despite failing.
        self.streams = {}
        self.ignored = set()  # serials taken back while lowered
        self.closed = False
        threading.Thread(target=self.run, daemon=True).start()

    def lower(self, reason, on, hold=OTHERS_HOLD):
        """Start or end a reason to keep them lowered, the end held `hold`
        seconds; never blocks. On the phone, the laptop's apps are left as
        they are: nobody is there to hear them."""
        if on and phone:
            return
        if on:
            self.reasons.add(reason)
        elif reason in self.reasons:
            self.reasons.discard(reason)
            self.until = max(self.until, time.monotonic() + hold)
        self.event.set()

    @staticmethod
    def same(a, b):
        return abs(a - b) <= 1e-3  # pw-dump prints 6 decimals

    def check(self, nodes):
        """Forget the streams gone, or taken back; with the lock held."""
        for serial, s in list(self.streams.items()):
            node = nodes.get(serial)
            info = (node or {}).get("info") or {}
            current = (
                props_volume(info)
                if node is not None
                and node.get("id") == s["id"]
                and (info.get("props") or {}).get("node.name") == s["name"]
                else None
            )
            if current is None:
                del self.streams[serial]
            elif not any(self.same(current, v) for v in s["expect"]):
                log(f"  {s['name']} changed its volume while lowered, left as is")
                del self.streams[serial]
                self.ignored.add(serial)
            else:
                s["expect"] = (current,)

    def write(self, s, volume):
        """Set a stream's volume; with the lock held. False if it failed."""
        s["expect"] = (s["expect"][-1], volume)
        if not self.save():  # first, so a crash right after can restore it
            return False
        try:
            StreamDucking.set_gain(str(s["id"]), volume)
        except (OSError, ValueError, subprocess.SubprocessError) as e:
            log(f"  could not set {s['name']}'s volume: {e}")
            return False
        return True

    def save(self):
        """Keep what is lowered in DUCKED_FILE; with the lock held. False if
        it failed."""
        try:
            if not self.streams:
                DUCKED_FILE.unlink(missing_ok=True)
                return True
            DUCKED_FILE.parent.mkdir(parents=True, exist_ok=True)
            tmp = DUCKED_FILE.with_suffix(".tmp")
            tmp.write_text(
                json.dumps([{"serial": k, **v} for k, v in self.streams.items()])
            )
            tmp.replace(DUCKED_FILE)
        except OSError as e:
            log(f"  could not save the lowered streams: {e}")
            return False
        return True

    def recover(self):
        """Take on what a crashed run left lowered, for run() to restore."""
        try:
            saved = json.loads(DUCKED_FILE.read_text())
        except FileNotFoundError:
            return
        except (OSError, ValueError) as e:
            log(f"  lowered streams unreadable: {e}")
            return
        with self.lock:
            for s in saved:
                try:
                    serial = s.pop("serial")
                    s["expect"] = tuple(float(v) for v in s["expect"])
                    s["base"] = float(s["base"])
                except (AttributeError, KeyError, TypeError, ValueError):
                    continue
                if isinstance(s.get("id"), int) and isinstance(s.get("name"), str):
                    self.streams[serial] = s
        if self.streams:
            log(f"  restoring {len(self.streams)} streams a crash left lowered")

    @staticmethod
    def nodes():
        """pw-dump's nodes by object.serial; raises if it can't be asked."""
        objects = pw_dump()
        if not objects:  # PipeWire always lists itself
            raise OSError("pw-dump failed")
        return {
            props["object.serial"]: o
            for o in objects
            if o.get("type") == "PipeWire:Interface:Node"
            and "object.serial" in (props := (o.get("info") or {}).get("props") or {})
        }

    def apply(self, down):
        """Bring the streams to the current level; lower new ones if `down`."""
        nodes = self.nodes()  # outside the lock: it can take seconds
        gain = 10 ** (self.level / 20)
        with self.lock:
            if self.closed:
                return
            self.check(nodes)
            if down:
                for serial, node in nodes.items():
                    if serial in self.streams or serial in self.ignored:
                        continue
                    base = props_volume(node.get("info") or {})
                    if app_playback(node) and base:
                        self.streams[serial] = {
                            "id": node["id"],
                            "name": node["info"]["props"].get("node.name", ""),
                            "base": base,
                            "expect": (base,),
                        }
            for serial, s in list(self.streams.items()):
                volume = s["base"] * gain
                done = self.same(s["expect"][-1], volume) or self.write(s, volume)
                if gain == 1 and done:
                    del self.streams[serial]  # restored
            self.save()

    def run(self):
        self.recover()
        low = 20 * math.log10(OTHERS_GAIN)
        last = time.monotonic()
        while True:
            self.event.clear()
            now = time.monotonic()
            # A step at most 0.1 s long, so a slow pw-dump doesn't skip the fade.
            step, last = min(now - last, 0.1), now
            down = bool(self.reasons) or now < self.until
            if down:
                self.level = max(low, self.level + low * step / OTHERS_FADE)
            else:
                self.level = min(0.0, self.level - low * step / OTHERS_RELEASE)
            if down or self.streams:
                try:
                    self.apply(down)
                except Exception as e:  # never worker_died() over the music
                    log(f"  could not lower other apps: {e!r}")
            if not down and self.level == 0.0 and not self.streams:
                self.ignored.clear()  # taken back for that reply only
            if self.level != (low if down else 0.0):
                timeout = 0.05  # fading
            elif down or self.streams:  # new streams, or restores to retry
                timeout = OTHERS_POLL
            else:
                timeout = None
            if not self.reasons and now < self.until:
                timeout = min(timeout or OTHERS_POLL, self.until - now)
            self.event.wait(timeout)
            if timeout is None:
                last = time.monotonic()  # idle time is no fade step

    def shutdown(self):
        """Restore every stream at once; nothing is lowered after this."""
        self.closed = True
        with self.lock:
            if not self.streams:
                return
            try:
                self.check(self.nodes())
            except (OSError, ValueError, subprocess.SubprocessError) as e:
                log(f"  could not restore other apps: {e}")
                return  # DUCKED_FILE stays for the next start
            for serial, s in list(self.streams.items()):
                if self.write(s, s["base"]):
                    del self.streams[serial]
            self.save()


class Speaker:
    """Reads text aloud with Kokoro, a sentence at a time, and can be cut off
    knowing how much was heard. On 6 threads Kokoro makes a sentence in a
    third of its playing time, so only a reply's first sentence waits on it."""

    def __init__(self, model_dir, others):
        self.model_dir = Path(model_dir)
        self.tts = None
        self.known = set()  # the lexicon's words, set by load()
        self.queue = queue.Queue()
        self.lock = threading.Lock()
        # Notified when a sentence is queued: run() waits on it while idle,
        # rather than waking 20 times a second for nothing.
        self.queued = threading.Condition(self.lock)
        self.generation = 0  # bumped by stop(), which drops what is queued
        self.player = None  # pw-play, while a reply is read
        self.player_name = None
        self.ducking = StreamDucking(self.current_playback)
        # Other apps are lowered for as long as a reply's player is open;
        # cue()'s chimes don't lower them.
        self.others = others
        self.started = None  # when the player was given its first audio
        self.played = []  # (sentence, reply, seconds) written to the player
        self.held = None  # (since, remaining sentences, words heard) of a cut
        self.making = None  # (sentence, reply) being synthesized
        threading.Thread(target=self.run, daemon=True).start()

    def load(self):
        # lexicon-extra.txt (kokoro-lexicon.py) last: its respellings win.
        lexicons = [
            self.model_dir / "lexicon-us-en.txt",
            self.model_dir / "lexicon-extra.txt",
        ]
        kokoro = sherpa_onnx.OfflineTtsKokoroModelConfig(
            model=str(self.model_dir / "model.onnx"),
            voices=str(self.model_dir / "voices.bin"),
            tokens=str(self.model_dir / "tokens.txt"),
            data_dir=str(self.model_dir / "espeak-ng-data"),
            lexicon=",".join(map(str, lexicons)),
        )
        # 8 threads is only 0.1 s faster on a short sentence; 6 leaves the
        # capture loop room to hear a barge-in while a reply is made.
        config = sherpa_onnx.OfflineTtsConfig(
            model=sherpa_onnx.OfflineTtsModelConfig(
                kokoro=kokoro, num_threads=6, provider="cpu"
            )
        )
        self.tts = sherpa_onnx.OfflineTts(config)
        known = set()
        for path in lexicons:
            with path.open(encoding="utf-8") as f:
                known.update(line.split(" ", 1)[0].lower() for line in f)
        self.known = known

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

    def hold(self, playback):
        """Hold the reply heard at onset, if it is still playing and the
        voice profile is on."""
        with self.lock:
            position = self.position()
            if (
                position is None
                or not settings["voiceProfile"]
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

    def cue(self, notes=(660, 880)):
        """A short, soft chime: two notes rising, a message is being sent;
        low and falling (WARN_NOTES), the user's speech was skipped or the
        message failed to send; three falling (CLEAR_NOTES), the context was
        cleared."""
        if not settings["readAloud"] or not settings["soundCues"] or args.dry_run:
            return
        rate = 24000
        t = np.arange(int(rate * 0.07)) / rate
        fade = np.minimum(1, np.minimum(t, t[::-1]) / 0.01)
        notes = [np.sin(2 * np.pi * f * t) * fade * 0.15 for f in notes]
        pcm = louder(
            np.concatenate([np.zeros(int(rate * lead_seconds())), *notes]),
            noise_boost()[0],
        )
        player = self.start_player(rate)
        try:
            player.stdin.write((pcm * 32767).astype("<i2").tobytes())
            player.stdin.close()
        except (BrokenPipeError, ValueError):
            pass
        threading.Thread(target=player.wait, daemon=True).start()

    def drop_unheard(self):
        """Drop the replies not begun yet, keeping the rest of the one being
        read; whether there were any."""
        with self.lock:
            begun = {reply for _, reply, _ in self.played} | {None}
            current = []
            while not self.queue.empty():
                generation, sentence, reply = self.queue.get_nowait()
                if generation == self.generation:
                    current.append((sentence, reply))
            kept = [(text, reply) for text, reply in current if reply in begun]
            dropped = len(kept) < len(current)
            if self.making is not None and self.making[1] not in begun:
                self.generation += 1  # run() drops the one being made
                dropped = True
            for sentence, reply in kept:
                self.queue.put((self.generation, sentence, reply))
        if dropped:
            log("  unheard replies dropped")
        return dropped

    def close_if_played(self):
        """Close the player once everything written has had time to play;
        with the lock held."""
        if self.player is not None:
            if time.monotonic() - self.started > self.length() + REPLY_PAUSE:
                self.close()

    def waits(self, generation, reply):
        """Whether a sentence just made waits for the user to finish: it
        would start a reading, or a new reply after the one read. Speech
        over the reply being read is a barge-in instead (VoiceProbe)."""
        with self.lock:
            if generation != self.generation or not user_speaking():
                return False
            if self.position() is not None and self.played[-1][1] == reply:
                return False
            self.close_if_played()
            return True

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
        self.others.lower("reply", False)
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
        for playback; when it does, it waits outside the lock. On the phone,
        into the call and nowhere else."""
        player = subprocess.Popen(
            [
                "pw-play",
                *phone_target(PHONE_SINK),
                "--raw",
                "--rate",
                str(rate),
                "--channels",
                "1",
                "--format",
                "s16",
                "--properties",
                f"{{ node.name = {name} media.role = Communication{phone_props()} }}",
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
            self.tts.generate("Hi.", sid=VOICE_ID, speed=settings["voiceSpeed"])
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
            if user_speaking() and self.player is None:
                # A reply waits until the user is done rather than starting
                # over them; see waits() for the one being made meanwhile.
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
                    self.close_if_played()
                continue
            if take is None:  # dropped by stop() or hold(), or reading is off
                continue
            generation, sentence, reply = take
            # Asked before the wait below, which ends when it is the reply's
            # turn: the lookup may take a moment, and must not follow that.
            boost, room = noise_boost()
            try:
                if self.tts is None:
                    self.load()
                said, unknown = sayable(sentence, self.known)
                if unknown:
                    log(f"  not in the voice's lexicon, so unsaid: {unknown}")
                # Nothing to say ("😀") makes no audio, at sample rate 0.
                audio = said and self.tts.generate(
                    said, sid=VOICE_ID, speed=settings["voiceSpeed"]
                )
            except Exception as e:
                log(f"speech failed: {e}")
                audio = None
            if not audio or not audio.sample_rate:
                with self.lock:
                    self.making = None
                continue
            while self.waits(generation, reply):
                if not settings["readAloud"]:
                    log("  reading switched off")
                    self.stop()  # drops this sentence too
                time.sleep(0.05)
            samples = np.clip(np.asarray(audio.samples, dtype=np.float32), -1, 1)
            seconds = len(samples) / audio.sample_rate
            samples = louder(samples, boost)
            pcm = (samples * 32767).astype("<i2").tobytes()
            with self.lock:
                self.making = None
                if generation != self.generation:
                    continue
                note = f" +{boost:.1f} dB, room {room:.0f} dBFS" if boost > 0 else ""
                log(f"  speak: {sentence!r}{note}")
                if args.dry_run:
                    continue
                if self.player is None:
                    self.player_name = f"auto-dictate-voice-{uuid.uuid4().hex}"
                    self.player = self.start_player(
                        audio.sample_rate, name=self.player_name
                    )
                    self.started = time.monotonic()
                    self.others.lower("reply", True)
                    lead = lead_seconds()
                    if lead:
                        self.played.append(("", reply, lead))
                        pcm = bytes(2 * int(lead * audio.sample_rate)) + pcm
                    set_speaking(True)
                else:
                    if self.played[-1][1] != reply:
                        gap = REPLY_PAUSE
                    elif self.played[-1][0].endswith((".", "!", "?")):
                        gap = settings["sentencePause"]
                    else:  # after a clause of a split first sentence
                        gap = 0
                    dry = time.monotonic() - self.started - self.length()
                    if dry > 0:
                        # The player ran dry in between, which paused
                        # already: time from now on.
                        self.ducking.set_target(None)
                        self.started += dry
                        gap -= dry
                    if gap > 0:  # heard as the end of the one before
                        self.played.append(("", self.played[-1][1], gap))
                        pcm = bytes(2 * int(gap * audio.sample_rate)) + pcm
                self.played.append((sentence, reply, seconds))
                player = self.player
            try:
                player.stdin.write(pcm)
                player.stdin.flush()
            except (BrokenPipeError, ValueError):  # stopped meanwhile
                pass


def at(thread):
    """The T3 tool arguments that locate a thread, given as (environmentId,
    threadId), the environment None for one on this machine."""
    env, thread_id = thread
    return {"threadId": thread_id, **({"environmentId": env} if env else {})}


class Voice:
    """Talking to a T3 thread rather than dictating into it.

    While a T3 window, focused or not, shows a thread of any project (its
    title is "project / thread title"), the user's English is sent to that
    thread through T3's MCP endpoint, an utterance at a time. A chime says a
    message is going. A message within RESTART of the last one to the
    thread restarts its turn.

    A coordinator thread's messages are also read aloud once finished,
    until another coordinator thread is talked to or the user types to this
    one: replies to a typed message stay silent. Other threads' replies are
    only shown.

    Speech holds the reading after a voice profile match. If the segment
    turns out to be noise or a backchannel ("mhm"), the reading goes on
    from the sentence it cut; otherwise the message sent ends with what was
    heard, [interrupted while hearing: "..."], or UNHEARD for replies
    dropped unread, and then SPOKEN. The notes go last
    because T3 shows a message from its tools by its first line. Said alone
    to a coordinator thread, or while a reply is read, "stop" and "repeat
    that" act on the reading and send nothing; otherwise they are sent."""

    def __init__(self, others):
        self.project = args.coordinator_project
        self.linked_coordinator = args.linked_coordinator
        self.t3 = T3(args.t3_token)
        self.speaker = Speaker(args.tts, others)
        self.lock = threading.Lock()
        self.thread = None  # the T3 thread read aloud
        self.after = None  # its items up to this position are dealt with
        self.spoken = set()  # the item ids of the replies queued
        self.complained = None  # the last error told, so it is told once
        # The thread when last read: working (for wait()) includes "waiting",
        # idle while background tasks run, which T3 won't restart; running
        # doesn't.
        self.working = self.running = False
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

    def wait(self, limit=180):
        """With --file: wait for the reply to be read before exiting."""
        deadline = time.monotonic() + limit
        while time.monotonic() < deadline:
            time.sleep(POLL_IDLE * 1.5)  # a read after the last change
            if not self.working and not self.speaker.busy:
                return

    def target(self, nodes):
        """The window title, "project / thread title", if a T3 window shows
        a thread, focused or not; the focused one first if several do."""
        for node in sorted(nodes, key=lambda n: not n.get("focused")):
            name = node.get("name") or ""
            if node.get("app_id") == T3_APP_ID and " / " in name:
                return name
        return None

    def reads(self, name):
        """Whether replies in the thread this window title names are read
        aloud: a coordinator thread's are."""
        return phone or name is None or name.partition(" / ")[0] == self.project

    def phone_thread(self):
        """Resolve the latest top-level thread when a phone command is ready.
        Settling a thread counts as an update, so an unsettled one goes
        first."""
        try:
            latest = max(
                (t for t in self.threads(complete=True) if not t.get("parentThreadId")),
                key=lambda t: (not t.get("settled"), t["updatedAt"]),
                default=None,
            )
            if latest is None:
                raise T3Error("no top-level coordinator thread")
            return (latest["environmentId"], latest["threadId"]), latest["title"]
        except (T3Error, LookupError, TypeError, ValueError) as e:
            self.complain(e)
            self.speaker.cue(WARN_NOTES)
            return None

    def change_source(self):
        """End playback and stop following replies to the previous source."""
        with self.lock:
            self.sent += 1  # invalidate a reply read in flight
            self.thread = None
            self.running = self.working = False
            self.last = None
            self.reply = ""
            self.speaker.stop()
        self.sent_event.set()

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
        else:
            return False
        return True

    def clear(self, title):
        """Start the next message to this thread in a fresh session; what a
        reply was cut off at means nothing there, so it is dropped."""
        if phone:
            target = self.phone_thread()
            if target is None:
                return
            key, title = target
        else:
            key = title
        self.speaker.stop()
        self.fresh.add(key)
        self.speaker.cue(CLEAR_NOTES)
        log(f"  voice: next message to {title!r} starts fresh")
        notify_segment(
            "Voice mode", "Context cleared: the next message starts a fresh session"
        )

    def send(self, text, title=None, thread=None, start=None, end=None):
        """Send through T3's API, to the coordinator thread given or the
        thread a T3 window title names, on the worker, so messages go in
        the order said. Then, in a coordinator thread, read aloud what the
        thread gets after its last item before the message. `start` and
        `end` are the speech's, on the segment clock.

        The chime plays first, not once T3 has the message: its round trip
        took 0.17s median and 0.74s p90 over 2026-12-03..10, longer than
        transcribing. A failure gets WARN_NOTES after it, and a notice."""
        self.speaker.cue()
        try:
            if thread is None:
                thread, status = self.find(title)
                aloud, running = self.reads(title), status in RUNNING
            else:
                if isinstance(thread, str):  # --coordinator-thread: one on this machine
                    thread = (None, thread)
                aloud, running = True, self.running and thread == self.thread
            if aloud:
                last = self.t3.call(
                    "t3_thread_read",
                    {
                        **at(thread),
                        "view": "activity",
                        "limit": 1,
                        "maxCharsPerItem": 1,
                    },
                )["items"]
            message = {**at(thread), "message": text, "mode": "auto"}
            key = thread if phone else title
            if key in self.fresh:
                message["freshContext"] = True
            elif (
                self.last
                and self.last[0] == thread
                and start is not None
                and self.last[1] is not None
                and start - self.last[1] <= RESTART
                and running
            ):
                message["mode"] = "restart"
                log(
                    f"  voice: restart, after {(start - self.last[1]) * FRAME / RATE:.1f}s"
                )
            # Read after the reply to this message, they would sound like
            # part of it: the coordinator takes up what still matters. What
            # a restarted turn said goes with it.
            if (
                thread == self.thread
                and self.speaker.drop_unheard()
                and message["mode"] == "auto"
                and key not in self.fresh
            ):
                message["message"] = (
                    text.removesuffix(SPOKEN) + UNHEARD + "\n\n" + SPOKEN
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
            self.fresh.discard(key)
            self.last = (thread, end)
        except T3Error as e:
            self.speaker.cue(WARN_NOTES)
            self.complain(e)
            return
        self.complained = None
        if not aloud:
            # The coordinator thread followed, if any, is still read.
            log(f"  voice: sent to {thread}, not read aloud")
            return
        with self.lock:
            self.sent += 1
            self.thread, self.spoken, self.aloud = thread, set(), True
            self.after = last[-1]["position"] if last else -1
        self.sent_event.set()
        log(f"  voice: following {thread}")

    def complain(self, error):
        log(f"  voice: {error}")
        if str(error) != self.complained:
            self.complained = str(error)
            notify_segment("Voice mode", str(error))

    def find(self, name):
        """The one thread the T3 window title "project / thread title"
        names, on whichever machine, and its status. Settled threads count
        only if no unsettled one has the title; T3 lists no archived ones.
        The title names neither machine nor thread id, so a title that more
        than one of these has, on one machine or several, is refused rather
        than one guessed, as is any lookup a machine did not answer: the
        message could steer an agent not on screen."""
        project, _, title = name.partition(" / ")
        named = [t for t in self.threads(project, title) if t["title"] == title]
        if not named:
            raise T3Error(f"no thread called {title!r} in {project}")
        named = [t for t in named if not t.get("settled")] or named
        if len(named) > 1:
            machines = " and ".join(dict.fromkeys(t["machine"] for t in named))
            raise T3Error(
                f"{len(named)} threads called {title!r} in {project}, "
                f"on {machines}: rename one"
            )
        thread = named[0]
        return (thread["environmentId"], thread["threadId"]), thread.get("status")

    def threads(self, project=None, title=None, complete=False):
        """The threads of the T3 projects called `project` (the
        coordinator's by default) on this machine and every reachable
        linked one, with "environmentId" and "machine", its name; with
        `title`, only those whose title contains it.

        `complete`, for the phone, which has no screen to choose a thread
        on: only the coordinator projects' top-level threads, and with
        --linked-coordinator only those of the one such project on a linked
        machine, at the NixOS module's project directory."""
        project = project or self.project
        try:
            links = self.t3.call("t3_environment_links", {})["links"]
        except T3Error as e:
            raise T3Error(f"linked machines unknown: {e}") from e
        places = [] if complete and self.linked_coordinator else [None]
        places += [
            link["environmentId"] for link in links if link.get("status") == "reachable"
        ]
        machines = {link["environmentId"]: link.get("label") for link in links}
        workspace = str(Path("/etc") / self.project)
        projects = []
        for env in places:
            where = {"environmentId": env} if env else {}
            listed = self.call_on(env, "t3_project_list", {**where, "limit": 200})
            for found in listed["projects"]:
                if found["title"] != project or found.get("deletedAt"):
                    continue
                coordinator = project == self.project and (
                    not self.linked_coordinator
                    or (
                        env is not None
                        and not found.get("archivedAt")
                        and found.get("workspaceRoot") == workspace
                    )
                )
                projects.append((where, found["id"], coordinator))

        if complete:
            destinations = sum(coordinator for _, _, coordinator in projects)
            if self.linked_coordinator and destinations > 1:
                raise T3Error(f"multiple linked T3 coordinator projects at {workspace}")
            if not destinations:
                if self.linked_coordinator:
                    raise T3Error(f"no reachable T3 coordinator project at {workspace}")
                raise T3Error(f"no T3 project called {project}")
        elif not projects:
            raise T3Error(f"no T3 project called {project}")

        threads = []
        for where, project_id, coordinator in projects:
            if complete and not coordinator:
                continue
            env = where.get("environmentId")
            machine = (machines[env] or env) if env else "this machine"
            params = {**where, "projectId": project_id, "limit": 50}
            if title is not None:
                params["titleContains"] = title
            if complete:
                params["includeSubagents"] = False
            while True:
                listed = self.call_on(env, "t3_thread_list", params)
                threads.extend(
                    {**t, "environmentId": env, "machine": machine}
                    for t in listed["threads"]
                )
                if listed.get("nextCursor") is None:
                    break
                params["cursor"] = listed["nextCursor"]
        return threads

    def call_on(self, env, tool, arguments):
        """Call a T3 tool, saying which linked machine did not answer."""
        try:
            return self.t3.call(tool, arguments)
        except T3Error as e:
            if env is None:
                raise
            raise T3Error(f"linked machine {env} did not answer: {e}") from e

    def read(self):
        """Read each finished message in the followed thread aloud."""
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
                            **at(thread),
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
                self.complain(e)
                time.sleep(POLL_IDLE)
                continue
            running = status in RUNNING
            working = running or status == "waiting"
            with self.lock:
                if self.thread == thread and self.sent == sent:
                    self.running, self.working = running, working
            # Dealt with: the messages up to the first still streaming. Their
            # positions are the activity's, so they skip numbers. T3 can
            # record background wakes as provider- or server-authored messages.
            # Those inherit the last input's delivery mode. A typed message
            # switches it off. A cut-off reply is not read.
            done, done_aloud, settled = after, aloud, True
            for item in items:
                if item["type"] == "user_message" and not (
                    item.get("createdBy") == "agent"
                    and item.get("creationSource") in {"provider", "server"}
                ):
                    aloud = item["text"].rstrip().endswith(SPOKEN)
                elif (
                    item["type"] == "assistant_message"
                    and aloud
                    and item["status"] == "completed"
                ):
                    self.speak(thread, sent, item)
                settled = settled and item["status"] != "running"
                if settled:
                    done, done_aloud = item["position"], aloud
            # A read begun before the last send may predate its turn.
            with self.lock:
                if self.thread == thread and self.sent == sent and done != after:
                    self.after, self.aloud = done, done_aloud
            self.sent_event.wait(
                POLL_RUNNING
                if working or info.get("pendingBackgroundTasks")
                else POLL_IDLE
            )
            self.sent_event.clear()

    def speak(self, thread, sent, item):
        """Queue a finished message, unless it was queued already."""
        text = speakable(item["text"])
        with self.lock:
            if self.thread != thread or self.sent != sent:
                return
            if item["itemId"] in self.spoken or not text:
                return
            self.reply = text
            self.spoken.add(item["itemId"])
            self.speaker.say(text, reply=(sent, item["itemId"]))


def focused_window(nodes):
    """The focused sway node, or None."""
    return next((n for n in nodes if n.get("focused")), None)


class Utterance:
    """What was said since the last commit, or typed since the last long
    pause, and the audio of its last turn, which a segment joining it is
    judged with (see joins()).

    Dictated, each segment is typed as soon as it is transcribed, after what
    is on screen; talked to a T3 thread, it waits for commit().
    Text once typed stays as it is: a pause may leave "I want to. Change
    it." where one sentence was said, which agents don't mind."""

    told_keypresses = False  # whether auto-submit said it can't work

    def __init__(self):
        self.audio = np.zeros(0, dtype=np.int16)
        self.end = self.window = None
        self.shown = ""  # what was typed, or the message, cleaned
        self.keys = None  # the keypress token after typing
        self.start = None  # where its first segment's speech started
        self.title = None  # the T3 window title talked to, if not dictated
        self.talking = False
        self.note = ""  # what was heard of a reply the speech interrupted
        self.pending = False  # whether a commit has something to do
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
        title) for a T3 thread talked to, and that window title."""
        if phone:
            return ("voice", None), None  # resolve the thread at commit
        focused = focused_window(nodes)
        # Auto-send off in the bar: a T3 thread is dictated into like any
        # other window, and only while it is focused.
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
        ):
            return False
        window, _ = self.place([] if args.file else sway_nodes())
        return self.follows(start, window, joined=True)

    def add(self, audio, text, start, end, overheard=None, joined=False):
        """Type or keep the segment's text. `joined`: it was judged with
        this utterance's audio (see joins()), and its text is only its own
        words."""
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
        if talking and not joined:
            # These act at once, and on nothing said before.
            if CLEAR.match(text):
                self.commit()
                self.__init__()
                voice.clear(title)
                return
            if (voice.reads(title) or voice.speaker.busy) and voice.playback(text):
                return
        elif (
            not talking
            and not joined
            and any(c.match(text) for c in PLAYBACK)
            and len(WORD.findall(text)) == 1
        ):
            # Let through for T3 threads only: a lone word is too often
            # misheard to type.
            log("  playback command outside a T3 thread, dropped")
            return
        follows = self.follows(start, window, joined)
        if joined and not follows:
            # Judged only as part of it, it means nothing elsewhere.
            log("  moved on while it was judged: dropped")
            return
        if SEND.match(text):
            # A "send it" of its own: commit what is open at once. Dictated, Enter goes to what is focused even with nothing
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
        if follows:
            # The turn's audio, for a segment joining it next: a turn after
            # a commit starts its own, and past MAX_CONTEXT this segment's
            # alone is kept.
            buffer = audio if self.committed else np.concatenate([self.audio, audio])
            if len(buffer) > MAX_CONTEXT * FRAME:
                buffer = audio
        else:
            # A message open goes first, as it was. Dictated text stays on
            # screen; Enter now would go where it did not (a new window).
            if self.talking:
                self.commit()
            self.__init__()
            self.start, self.title, self.talking = start, title, talking
            buffer = audio
        cleaned, send = send_it(clean(text))
        if cleaned != text or send:
            log(f"  cleaned: {cleaned!r}" + (", send" if send else ""))
        if talking:
            if cleaned and overheard and not self.note:
                self.note = f'[interrupted while hearing: "{overheard}"]'
            shown = f"{self.shown} {cleaned}".strip()
        else:
            # The space a following segment needs, unless the prompt is sent.
            shown = self.shown + cleaned
            shown = shown.rstrip() if send else shown + (" " if cleaned else "")
            if not type_text(self.shown, shown):
                # What is on screen is unknown: nothing to submit.
                self.__init__()
                return
        self.audio, self.shown = buffer, shown
        self.end, self.window = end, window
        self.committed = False
        self.pending = self.pending or bool(cleaned)
        if args.keypresses and not talking:
            self.keys = keypresses()
        if send:
            if talking:
                self.commit()
            else:
                press_enter()
            self.__init__()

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
            thread = args.coordinator_thread if args.file else None
            if phone:
                target = voice.phone_thread()
                if target is None:
                    self.__init__()
                    return
                thread, self.title = target
            message = self.shown.strip()
            if self.note and (thread if phone else self.title) not in voice.fresh:
                message += "\n\n" + self.note  # a fresh session has no use for it
            message += "\n\n" + SPOKEN
            log(f"  voice: send {message!r}")
            voice.send(
                message,
                self.title,
                thread,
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
    alone=None,
):
    """The segment's text and words, and whether it is a lone word to hold.
    The text is None if it is something other than English,
    "" if it is nothing to go by (noise, a lone word). `ended` says what
    ended the segment, for the log.

    `before` is the audio of the utterance the segment joins (see
    Utterance.joins()). Parakeet hears both, and the text is judged with it,
    as one, as it was while a pause that short did not end a segment; the
    text returned is the segment's own words, and who spoke is judged on
    the segment alone.

    `unfinished`: Smart Turn said the speaker isn't done. Text too short,
    unsure or not English yet is then held like a lone word, and judged with
    what follows, as one segment held through the pause was.

    `live`: the live voice check matched the segment, so it is most likely
    the user's and Parakeet starts at once, as before the voice gate.

    `alone`: whether it may be a command, said alone; by default, when there
    is no `before`. A segment that joins a turn is none, even when the pass
    over both fails and it is judged by itself."""
    if alone is None:
        alone = before is None
    seconds = len(audio) / RATE
    # On the phone, baresip records the replies to send them: a recorder too.
    if not args.file and not phone and (app := other_recorder()):
        log(f"{seconds:.1f}s: dropped, {app} is recording")
        return None, [], False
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
            return None, [], False
    # Who spoke is told while Parakeet transcribes, in its own process.
    # Its reply is read even if that fails, or the next segment would get it.
    transcribe.send(audio if before is None else np.concatenate([before, audio]))
    try:
        similar, c50 = listener(audio, similar)
        if on_voice is not None:
            on_voice(similar, c50)
    finally:
        whole, all_words, language = transcribe.receive()
    if before is not None and not all_words:
        # Failed, or too long for one pass, which leaves out the words'
        # timing: the segment alone, then.
        log("  no word timing for the joined pass: judged alone")
        return judge(
            audio,
            ended,
            transcribe,
            listener,
            identifier,
            vocabulary,
            report,
            unfinished=unfinished,
            live=True,  # the voice gate passed already, if it ran
            alone=False,
        )
    # The segment's own words, on its own clock: those mostly after the
    # audio before, as a word can start a frame or two early.
    cut = 0 if before is None else len(before) * 1000 // RATE
    words = [
        {**w, "t0": max(0, w["t0"] - cut), "t1": max(0, w["t1"] - cut)}
        for w in all_words
        if w["t0"] + w["t1"] >= 2 * cut
    ]
    text = whole if before is None else " ".join(w["text"] for w in words)
    p = [w["p"] for w in all_words if "p" in w]
    # Every word's confidence, whatever the verdict, so any rule can be tried
    # on the log; with what it continues, those words' too.
    # "p min": each word's least sure token. Lines before 2026-12-03 say
    # "p" and hold the mean of its tokens, which runs higher; don't compare
    # the two.
    joined = "" if before is None else f" with {len(all_words) - len(words)} before"
    head = f"{seconds:.1f}s {ended} -> {time.monotonic() - started:.2f}s p min{joined} [{' '.join(f'{x:.2f}' for x in p)}]"
    if not text:  # noise, or a cough after what it joins
        return "", words, False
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
    # The probe's score, for the log only: of all Parakeet heard, as "p" is,
    # and "none" where it gave none, never 0.
    if language is not None:
        scorer, score = language
        scores += f", lang {scorer} " + ("none" if score is None else f"{score:+.3f}")

    def verdict(kind, why, result):
        # Only typed text, the user's English, is logged as it is, ending
        # " type: 'text'" for dictation-replacements; the rest as a hash.
        # The segment's own words only: what it continues was logged.
        said = f"type: {text!r}" if kind == "typed" else digest(text)
        log(f"{head} {kind}, {why}, {scores}, {said}")
        report(kind, why, text, scores, language)
        return result

    def skip(why, result):
        # Up to MAX_SEGMENT, as one segment held through the pauses would be.
        if unfinished and len(audio) < MAX_SEGMENT * FRAME:
            # Clearly another language, it won't turn English with what
            # follows, and held it would keep the worker on it: skipped as
            # finished text would be, and what follows is judged on its own.
            if lang := foreign(whole, identifier, vocabulary):
                return verdict("skipped", f"{why}, clearly not English, {lang}", result)
            return verdict("held", f"unfinished, {why}", ("", words, True))
        return verdict("skipped", why, result)

    other = []
    if similar is not None and similar < MIN_VOICE and settings["voiceProfile"]:
        other.append(f"voice profile {similar:.2f}")
    if c50 < MIN_C50:
        other.append(f"echo C50 {c50:.0f}")
    if other:  # another voice: ends the utterance, as a drop does
        return verdict("skipped", ", ".join(other), (None, words, False))
    # Commands are what the segment says alone; after what it joins, only
    # "send it" is one, as "make it faster" is not.
    if SEND.match(text) or (alone and is_command(text)):
        return verdict("typed", "command", (text, words, False))
    if unsure:
        return skip("confidence " + ", ".join(unsure), ("", words, False))
    if count == 1 and found[0].lower() in LONE_WORDS:
        return verdict("typed", "lone word listed", (text, words, False))
    if count == 1:
        return verdict("held", "one word", ("", words, True))
    if count < MIN_WORDS:
        return skip("too short", ("", words, False))
    english, why = is_english(whole, identifier, vocabulary)
    if not english:
        return skip(f"not English, {why}", (None, words, False))
    return verdict("typed", why, (text, words, False))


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


# The capture loop's events, in the order heard.
COMMIT = object()
SOURCE_CHANGED = object()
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
        if segment is COMMIT or segment is SOURCE_CHANGED:
            if segment is SOURCE_CHANGED:
                lone = lone_keys = last_end = None
            elif lone is not None and lone.unfinished:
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
            if segment is SOURCE_CHANGED:
                utterance = Utterance()
            else:
                # Left open, a dictation continues under CONTINUE's rules.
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

        def report(verdict, why, text, scores, language=None):
            note.update(verdict=verdict, reason=why, text=text, scores=scores)
            if language is not None:  # its score null where it gave none
                note.update(zip(("language_scorer", "language_score"), language))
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
                    settings["autoSend"]
                    and (phone or voice.target(sway_nodes()) is not None)
                ):
                    voice.speaker.cue(WARN_NOTES)

        judged = False
        try:
            try:
                joins = utterance.joins(start, segment.joined)
                text, words, hold = judge(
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
                    audio, text, start, end, barged[2] if barged else None, joins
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
        self.history = collections.deque(maxlen=PREROLL)  # kept while idle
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
        ambient.add(level)
        self.floor = level if self.floor is None else min(level, self.floor + 0.05)
        self.history.append(frame)
        if level < self.floor + GATE:
            self.warm = False
            return
        if not self.warm:
            # Replay the pre-roll, so the VAD's state has caught up by now
            # and a quiet first sound is still in the segment.
            self.vad.reset()
            for f in list(self.history)[:-1]:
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


class Relinked(Exception):
    """The phone link was switched on or off: hear the other source."""


def capture_source():
    """True for the phone, False for the mic, None when neither was requested."""
    if voice and args.phone_link and os.path.exists(args.phone_link):
        return True
    if args.local_dictation and not os.path.isdir(args.local_dictation):
        return None
    return False


def microphone_frames(segmenter):
    """Frames from the microphone, or the phone's call while `phone`, until
    the charger is pulled (not while on the phone) or the link changes.

    Wakes a few times a second and takes everything the pipe holds, rather
    than a blocking read that would wake on every PipeWire cycle. A 1 MiB pipe
    holds 32 s of audio, so even a stalled loop drops nothing. Nothing may
    come at all, from the call's source with no call in it, so the pipe is
    read only when it holds something.
    """
    rec = subprocess.Popen(
        [
            "pw-record",
            *phone_target(PHONE_SOURCE),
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
            f"{{ node.name = {NODE_NAME}{phone_props()} }}",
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
                if capture_source() != phone:
                    raise Relinked
                if was and not mains and not phone:
                    raise Unplugged
            # Check often enough to duck when speech starts and to commit on time.
            idle = segmenter.idle and commit_at is None and not speaking
            time.sleep(IDLE_POLL if idle else ACTIVE_POLL)
            if not select.select([fd], [], [], 0)[0]:
                continue
            data = os.read(fd, 1 << 20)
            if not data and phone:
                # The link's source isn't there (yet): its unit is starting
                # or stopping.
                log("the call's source is missing: trying again")
                time.sleep(1)
                raise Relinked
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
    others = OthersDucking()
    # On SIGTERM and unplugging; a crash leaves it to the next start.
    atexit.register(others.shutdown)
    if args.coordinator_project and args.tts and args.t3_token:
        voice = Voice(others)
    probe = None if args.file else VoiceProbe(voice.speaker if voice else None, others)
    threading.Thread(target=worker, args=(probe,), daemon=True).start()
    segmenter = Segmenter(Vad(args.vad), SmartTurn(args.turn), probe)
    if args.file:
        for frame in file_frames(args.file):
            segmenter.feed(frame)
        segments.join()
        if voice:
            voice.wait()
    else:
        while True:
            source = capture_source()
            if source is None:
                time.sleep(ACTIVE_POLL)
                continue
            phone = source
            log("hearing the phone's call" if phone else "hearing the microphone")
            try:
                for frame in microphone_frames(segmenter):
                    segmenter.feed(frame)
            except Unplugged:
                log("charger unplugged: stopping")
                if args.local_dictation:
                    subprocess.run(
                        [
                            "systemctl",
                            "--user",
                            "--no-block",
                            "stop",
                            "auto-dictate-local.service",
                        ],
                        check=True,
                    )
                break
            except Relinked:
                # What was being said, or read, went to the other side: it
                # is dropped. What was said before goes, judged and sent as
                # it would have been, before anything is heard the new way.
                if not segmenter.idle and segmenter.probe is not None:
                    segmenter.probe.stop()
                segmenter.reset()
                segmenter.recent.clear()
                segmenter.floor = None
                ambient.clear()
                commit_at = None
                with commits_lock:
                    commits_queued += 1
                segments.put(SOURCE_CHANGED)
                segments.join()
                if voice:
                    voice.change_source()
