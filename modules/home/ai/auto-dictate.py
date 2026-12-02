"""Always-on English dictation: type what is said in English, drop the rest.

Microphone -> loudness gate -> Silero VAD -> a segment per turn -> (worker)
Parakeet -> is the text English? -> wtype, English only.

A turn ends where Smart Turn says so: after TURN_CHECK of silence it is asked,
on the segment's audio, whether the speaker is done, which it tells from
intonation and pace rather than the pause's length. A "no" keeps the segment
open through hesitations ("I want to... change the bar"), up to PAUSE of
silence, which then ends it anyway. Each segment's log line says which of the
two ended it, with Smart Turn's probability, so the threshold can be tuned on
the timeouts: "turn 0.91" or "timeout, turn 0.10", then the gap since the
previous segment, which shows a turn ended too early and spoken on at once.
A "held:" line follows with the pauses Smart Turn waited through, marked in
the text where they fell: "Could we [1.2s 0.01] like listen to...".

Whether the text is English is judged from what Parakeet wrote, which is all
there is: it writes Swiss German, or speech it can't place, in whichever of its
25 languages comes closest. Text whose every word is in an English word list
is typed. Text with other words is typed only if it is longer than SHORT_WORDS
and langid says English. langid weighs letters, which takes many words: it
scores "Daar said." and "Looks good." the same, and calls "If we lose
confidence." Spanish at 0.98.

Every transcript is logged with Parakeet's confidence in each word (our patch
to voxtype's worker sends it), dropped ones and single words included, to see
whether that alone would tell its guesses at Swiss German apart from English.
It decides nothing yet.

A segment that follows a typed one closely, into the same window, continues
its utterance: the utterance's audio is transcribed again as one, and what was
typed is corrected to that, backspacing only from where the two differ. So
"Hello there. " followed by "how are you" ends up "Hello there, how are you? "
rather than with a full stop in the middle. Only the part not yet final is
transcribed again: once two passes in a row agree on the words up to a
sentence end, that text is final and its audio is dropped, so a long utterance
costs no more per segment than a short one. The segment alone still decides
whether it is English; one that isn't, or that another app records, ends the
utterance, while noise and lone words are skipped without ending it.

A lone word other than LONE_WORDS is held rather than dropped: a segment that
follows it within CONTINUE, with no key pressed in between, is transcribed and
judged with it in front, so "Okay." then "let's see if this works" is typed as
one sentence, and "Okay." then "das funktioniert" is dropped as one.
Backspacing assumes nothing was typed into that window in between. With
--keypresses, a token the keypress-activity service changes whenever a
physical key is pressed, a press in between starts a new utterance, and a
segment up to CONTINUE_WATCHED later continues it. Without, only CONTINUE
keeps that unlikely.

Parakeet runs in voxtype's own GGUF worker, started once and kept: `voxtype
transcribe` would load the model for every segment, 0.3 s of a 0.4 s call.

Capture carries on while a segment is transcribed: segments go on a queue that
a worker thread drains. It runs on battery too, but unplugging the charger
while it listens stops it, with a clean exit, which its unit does not restart:
plugging back in does not start it again, the toggle does.

A segment is dropped rather than typed while any other app records the
microphone: a call, or voxtype's own dictation, which is typing it already.

It runs as a Type=notify systemd user unit, and tells systemd it is ready
once the microphone is open. Its state is the unit's status text, which the
bar shows: "listening", or "recording" while a segment is open. The capture
loop reads every IDLE_POLL while idle, so "recording" arrives up to that late.

Usage: auto-dictate VAD_ONNX TURN_ONNX GGUF_WORKER MODEL WORDS [--file WAV] [--dry-run]

MODEL is a file name in voxtype's model directory, as in its config. WORDS is
an English word list, one word per line.
"""

import argparse
import fcntl
import json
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
import wave
from pathlib import Path

import langid.langid
import numpy as np
import onnxruntime as ort

RATE = 16000
FRAME = 512  # 32 ms, the only size Silero takes at 16 kHz
CONTEXT = 64  # samples of the previous frame Silero expects in front


def frames(seconds):
    return int(seconds * RATE / FRAME)


START = 0.5  # speech probability that opens a segment
STOP = 0.35  # below this a frame counts as silence
TURN_CHECK = frames(0.2)  # silence after which Smart Turn is asked, as Pipecat does
TURN_DONE = 0.5  # Smart Turn's probability that ends the segment there
TURN_SECONDS = 8  # the audio Smart Turn takes, the turn's last 8 s
# Silence that ends a segment when Smart Turn says the speaker isn't done.
# A plain 0.5 s here cut "Could we -" and "Like" off mid-sentence.
PAUSE = frames(1.5)
MIN_SPEECH = frames(0.4)  # shorter segments are noise
MAX_SEGMENT = frames(30)
PREROLL = frames(0.5)  # audio kept from before the VAD fired
GATE = 10  # dB over the noise floor that wakes the VAD

CONTINUE = frames(3)  # a gap up to this after a typed segment continues it...
CONTINUE_WATCHED = frames(10)  # ...or this, when keypresses tell typing apart
MAX_UTTERANCE = frames(30)  # this much audio not yet final starts a new one
SAME_TIME = 240  # ms two passes may place the same word apart, 3 encoder frames
SENTENCE_END = (".", "?", "!")

IDLE_POLL = 0.5  # seconds between reads, and charger checks, while idle...
ACTIVE_POLL = 0.05  # ...while a segment is open

# The 25 Parakeet writes. Fewer would force its other output onto one of them:
# out of en/de/fr/it, Norwegian-looking text came out English at 0.999. More
# only add languages that short English can be mistaken for.
LANGUAGES = (
    "bg cs da de el en es et fi fr hr hu it lt lv mt nl pl pt ro ru sk sl sv uk".split()
)
MIN_CONFIDENCE = 0.8
MIN_WORDS = 2  # a single word is too easily misheard as English...
# ...except these, typed alone; replies to an agent's question. Parakeet's
# confidence can't stand in for this list: it gave "Schweizerdeutsche." 0.95
# and "Конфиденс." 0.94, as high as the English words it was given.
LONE_WORDS = {"yes", "no", "okay", "ok", "continue"}
SHORT_WORDS = 3  # up to this many, every word has to be in the word list
WORD = re.compile(r"[^\W\d_]+(?:'[^\W\d_]+)?")  # letters, with "don't" as one word

NODE_NAME = "auto-dictate"
# Services that hold the microphone all the time without anyone talking to
# them; another recorder means a call, or voxtype's own dictation.
IGNORED_UNITS = ("numen.service",)

p = argparse.ArgumentParser()
p.add_argument("vad")
p.add_argument("turn")
p.add_argument("worker")
p.add_argument("model")
p.add_argument("words")
p.add_argument("--file", help="read a 16 kHz mono WAV instead of the microphone")
p.add_argument("--dry-run", action="store_true", help="log instead of typing")
p.add_argument("--keypresses", help="token that changes when a key is pressed")
args = p.parse_args()
if args.keypresses:
    CONTINUE = CONTINUE_WATCHED


def log(*a):
    print(*a, file=sys.stderr, flush=True)


state = None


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


def emit(new):
    """Report the state as the unit's status; the first one also means ready."""
    global state
    if new != state:
        state = new
        notify(f"READY=1\nSTATUS={state}")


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


def systemd_unit(pid):
    try:
        return Path(f"/proc/{pid}/cgroup").read_text().strip().rsplit("/", 1)[-1]
    except (OSError, ValueError):
        return ""


def other_recorder():
    """Name of another app recording from a microphone, if one is.

    A stream's own properties often don't say whose it is (numen records
    through arecord, which shows up as ".aplay-wrapped"), but its client
    carries the process id, and that process's cgroup names its unit.
    """
    try:
        objects = json.loads(
            subprocess.run(
                ["pw-dump"], capture_output=True, text=True, timeout=5
            ).stdout
        )
    except (ValueError, subprocess.SubprocessError):
        return None
    props = {o["id"]: (o.get("info") or {}).get("props") or {} for o in objects}
    for node in props.values():
        if node.get("media.class") != "Stream/Input/Audio":
            continue
        if node.get("node.name") == NODE_NAME:
            continue
        client = props.get(node.get("client.id"), {})
        if systemd_unit(client.get("application.process.id")) in IGNORED_UNITS:
            continue
        return node.get("application.name") or node.get("node.name") or "another app"
    return None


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

    def start(self):
        self.proc = subprocess.Popen(
            [args.worker, "--engine", "parakeet", "--config-json", self.config],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        if self.proc.stdout.readline().strip() != b"READY":
            raise RuntimeError("the GGUF worker did not start")

    def __call__(self, audio):
        if self.proc is None or self.proc.poll() is not None:
            self.start()
        x = (audio / np.float32(32768)).astype("<f4")
        self.proc.stdin.write(struct.pack("<I", len(x)) + x.tobytes())
        self.proc.stdin.flush()
        reply = json.loads(self.proc.stdout.readline() or b"{}")
        if not reply.get("ok"):
            log(f"transcription failed: {reply.get('error', 'worker exited')}")
            self.proc.kill()
            return "", []
        return reply["text"].strip(), reply.get("words", [])


def focused_window():
    """Sway's focused container, or None if it can't be told."""
    try:
        node = json.loads(
            subprocess.run(
                ["swaymsg", "-t", "get_tree"], capture_output=True, text=True, timeout=2
            ).stdout
        )
    except (ValueError, subprocess.SubprocessError):
        return None
    stack = [node]
    while stack:
        node = stack.pop()
        if node.get("focused"):
            return node.get("id")
        stack += node.get("nodes", []) + node.get("floating_nodes", [])
    return None


def keypresses():
    """The keypress token, or None if there is none to go by."""
    try:
        return Path(args.keypresses).read_text().strip() or None
    except OSError:
        return None


def type_text(old, new):
    """Turn the typed `old` into `new`, backspacing from where they differ."""
    keep = len(os.path.commonprefix([old, new]))
    erase, add = len(old) - keep, new[keep:]
    if args.dry_run or (not erase and not add):
        return
    keys = ["-k", "BackSpace"] * erase
    subprocess.run(
        ["wtype", *keys, "--", add] if add else ["wtype", *keys], check=False
    )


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


class Utterance:
    """What was typed since the last long pause and is not final yet, the
    audio it came from, and the words of the last pass over that audio."""

    def __init__(self):
        self.audio = np.zeros(0, dtype=np.int16)
        self.typed, self.words, self.end, self.window = "", [], None, None
        self.keys = None  # the keypress token after typing

    def follows(self, start, window):
        return (
            self.end is not None
            and start - self.end <= CONTINUE
            and window == self.window
            and (window is not None or args.file)
            and self.untouched()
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

    def add(self, audio, text, words, start, end, transcribe):
        window = None if args.file else focused_window()
        follows = self.follows(start, window)
        if follows and len(self.audio) >= MAX_UTTERANCE * FRAME:
            # Logged to see whether it happens: only when the cap alone ends it.
            log(
                f"  max utterance: {len(self.audio) / RATE:.1f}s not final, "
                f"starting anew after {self.typed.rstrip()!r}"
            )
            follows = False
        if follows:
            buffer = np.concatenate([self.audio, audio])
            whole, now = transcribe(buffer)
            if not whole:  # the worker failed: append the segment as it is
                whole, now = f"{self.typed.rstrip()} {text}", []
            log(f"  revised: {self.typed.rstrip()!r} -> {whole!r}")
            final = agreed_sentences(self.words, now)
        else:
            self.__init__()
            buffer, whole, now, final = audio, text, words, 0
        type_text(self.typed, whole + " ")
        self.audio, self.typed, self.words = buffer, whole + " ", now
        self.end, self.window = end, window
        if args.keypresses:
            self.keys = keypresses()
        if final:
            self.drop_final(final)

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
        t1 = done[-1]["t1"]
        cut = (t1 + rest[0]["t0"]) // 2 if rest else t1 + 300  # ms
        self.audio = self.audio[cut * RATE // 1000 :]
        self.typed = self.typed[len(prefix) :].lstrip()
        self.words = [{**w, "t0": w["t0"] - cut, "t1": w["t1"] - cut} for w in rest]
        log(f"  final: {prefix!r}, {len(self.audio) / RATE:.1f}s left")


def unknown_words(text, vocabulary):
    """Words of the text not in the list; an acronym like "PR" counts as known."""
    return [
        w
        for w in WORD.findall(text)
        if w.lower() not in vocabulary and not (w.isupper() and len(w) <= 5)
    ]


def judge(audio, ended, transcribe, identifier, vocabulary):
    """The segment's text, its words, and whether it is a lone word to hold.
    The text is None if it is something other than English, "" if it is
    nothing to go by (noise, a lone word). `ended` says what ended the
    segment, for the log."""
    seconds = len(audio) / RATE
    if not args.file and (app := other_recorder()):
        log(f"{seconds:.1f}s: dropped, {app} is recording")
        return None, [], False
    started = time.monotonic()
    text, words = transcribe(audio)
    p = [w["p"] for w in words if "p" in w]
    # Every word's confidence, whatever the verdict, so any rule can be tried
    # on the log.
    head = f"{seconds:.1f}s {ended} -> {time.monotonic() - started:.2f}s p [{' '.join(f'{x:.2f}' for x in p)}]"
    if not text:
        return "", words, False
    found = WORD.findall(text)  # so "820, 20." has none
    count = len(found)
    if count == 1 and found[0].lower() in LONE_WORDS:
        log(f"{head} lone word listed type: {text!r}")
        return text, words, False
    if count < MIN_WORDS:
        log(f"{head} hold, too short: {text!r}")
        return "", words, count == 1
    unknown = unknown_words(text, vocabulary)
    if not unknown:
        english, why = True, "all listed"
    elif count <= SHORT_WORDS:
        english, why = False, f"unknown {unknown}"
    else:
        lang, confidence = identifier.classify(text)
        english = lang == "en" and confidence >= MIN_CONFIDENCE
        why = f"{lang} {confidence:.2f} unknown {unknown}"
    verdict = "type" if english else "drop"
    log(f"{head} {why} {verdict}: {text!r}")
    return (text if english else None), words, False


def held(words, pauses):
    """The words with each pause Smart Turn held marked where it fell, as
    [seconds probability]: "Could we [1.2s 0.01] like listen to..."."""
    out, rest = [], list(pauses)
    for w in words:
        while rest and rest[0][0] < w["t0"]:
            _, seconds, p = rest.pop(0)
            out.append(f"[{seconds:.1f}s {p:.2f}]")
        out.append(w["text"])
    return " ".join(out)


segments = queue.Queue()


def worker():
    # Loaded here rather than at start, so the microphone is open meanwhile:
    # langid alone takes about 2 s to unpickle its model.
    transcribe = Parakeet()
    transcribe.start()
    identifier = langid.langid.LanguageIdentifier.from_modelstring(
        langid.langid.model, norm_probs=True
    )
    identifier.set_languages(LANGUAGES)
    with open(args.words, encoding="latin-1") as f:
        vocabulary = {line.strip().lower() for line in f}
    utterance = Utterance()
    last_end = None
    lone = None  # a lone word's (audio, start, end, keypress token), held back
    while True:
        audio, start, end, ended, pauses = segments.get()
        # The gap tells a turn cut too early, and spoken on at once, from a new one.
        if last_end is not None:
            ended += f", after {(start - last_end) * FRAME / RATE:.1f}s"
        last_end = end
        # A lone word held back goes in front, to be judged with what follows.
        if lone is not None:
            lone_audio, lone_start, lone_end, lone_keys = lone
            lone = None
            if start - lone_end <= CONTINUE and (
                not args.keypresses or keypresses() == lone_keys
            ):
                shift = len(lone_audio) * 1000 // RATE
                pauses = [(at + shift, s, p) for at, s, p in pauses]
                audio, start = np.concatenate([lone_audio, audio]), lone_start
                ended += ", with the held word"
        try:
            text, words, hold = judge(audio, ended, transcribe, identifier, vocabulary)
            if pauses:
                log(f"  held: {held(words, pauses)}")
            if hold:
                lone = (audio, start, end, keypresses() if args.keypresses else None)
            elif text is None:
                utterance = Utterance()
            elif text:
                utterance.add(audio, text, words, start, end, transcribe)
        except Exception as e:  # keep listening; the next segment retries
            log(f"segment failed: {e}")
            utterance = Utterance()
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
        self.filters = mel_filters()
        self.window = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(400) / 400)

    def features(self, audio):
        n = TURN_SECONDS * RATE
        x = audio[-n:].astype(np.float64) / 32768
        x = np.pad(x, (n - len(x), 0))
        x = (x - x.mean()) / np.sqrt(x.var() + 1e-7)
        x = np.pad(x, 200, mode="reflect")
        # 25 ms frames every 10 ms; Whisper drops the last.
        windows = np.lib.stride_tricks.sliding_window_view(x, 400)[::160][:-1]
        power = np.abs(np.fft.rfft(windows * self.window)) ** 2
        spec = np.log10(np.maximum(power @ self.filters, 1e-10))
        spec = (np.maximum(spec, spec.max() - 8) + 4) / 4
        return spec.T[None].astype(np.float32)

    def __call__(self, audio):
        """The probability that the turn in this audio is over."""
        out = self.session.run(None, {"input_features": self.features(audio)})
        return float(out[0][0][0])


class Segmenter:
    """Cuts speech into segments at the ends of turns and queues them."""

    def __init__(self, vad, turn):
        self.vad = vad
        self.turn = turn
        self.floor = None  # noise floor in dBFS: falls at once, rises slowly
        self.count = 0  # frames fed so far, the clock segments are stamped with
        self.reset()

    def reset(self):
        self.history = []  # the last PREROLL frames, kept while idle
        self.current = None  # frames of the open segment
        self.speech = self.silence = 0
        self.done = None  # Smart Turn's answer for the current pause
        self.pauses = []  # (ms into the segment, seconds, Smart Turn's answer)
        self.warm = False  # whether the VAD has seen every frame since a reset

    @property
    def idle(self):
        return self.current is None

    def feed(self, frame):
        self.count += 1
        if self.idle:
            self.listen(frame)
            return
        self.current.append(frame)
        if self.vad(frame) >= STOP:
            if self.done is not None:  # a pause Smart Turn held, for the log
                at = (len(self.current) - 1 - self.silence) * FRAME * 1000 // RATE
                self.pauses.append((at, self.silence * FRAME / RATE, self.done))
            self.speech += 1
            self.silence = 0
            self.done = None
        else:
            self.silence += 1
        if self.silence == TURN_CHECK and self.speech >= MIN_SPEECH:
            # On the capture thread: the pipe holds the audio meanwhile.
            self.done = self.turn(np.concatenate(self.current))
        if self.done is not None and self.done >= TURN_DONE:
            self.end(f"turn {self.done:.2f}")
        elif self.silence >= PAUSE:
            done = "unasked" if self.done is None else f"{self.done:.2f}"
            self.end(f"timeout, turn {done}")
        elif len(self.current) >= MAX_SEGMENT:
            self.end("max segment")

    def end(self, ended):
        if self.speech >= MIN_SPEECH:
            segments.put(
                (
                    np.concatenate(self.current),
                    self.count - len(self.current),
                    self.count - self.silence,
                    ended,
                    self.pauses,
                )
            )
        self.reset()
        emit("listening")

    def listen(self, frame):
        """Wait for speech, waking the VAD only for sound over the noise floor."""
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
            emit("recording")


def file_frames(path):
    with wave.open(path) as w:
        assert w.getframerate() == RATE and w.getnchannels() == 1
        pcm = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16)
    for i in range(0, len(pcm) - FRAME + 1, FRAME):
        yield pcm[i : i + FRAME]
    # Trailing silence, so the last segment closes.
    yield from [np.zeros(FRAME, dtype=np.int16)] * frames(2)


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
        mains = on_mains()
        while True:
            # A drop from mains to battery, not battery as such: started on
            # battery, it keeps going.
            mains, was = on_mains(), mains
            if was and not mains:
                raise Unplugged
            time.sleep(IDLE_POLL if segmenter.idle else ACTIVE_POLL)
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


# systemd stops it with SIGTERM; exit through the finally above.
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))


def worker_died(failure):
    """Exit when the worker dies, which would leave it listening to no end."""
    threading.__excepthook__(failure)
    os._exit(1)  # a failure, so systemd starts it again


threading.excepthook = worker_died
threading.Thread(target=worker, daemon=True).start()
segmenter = Segmenter(Vad(args.vad), SmartTurn(args.turn))

if args.file:
    for frame in file_frames(args.file):
        segmenter.feed(frame)
    segments.join()
else:
    try:
        for frame in microphone_frames(segmenter):
            segmenter.feed(frame)
    except Unplugged:
        log("charger unplugged: stopping")
