"""Suggest dictation replacements from words corrected by hand before sending.

auto-dictate logs every segment it types and every revision of an utterance.
Claude Code and Codex keep every prompt sent in their transcripts. A prompt
that holds a dictated text with exactly one word changed, and the rest the
same, is a correction: Parakeet heard one word and another was sent. That
pair is a candidate replacement. Everything else is ignored: prompts with no
dictated text close before them, texts rewritten in more than one place,
multi-word changes, and dictation that went somewhere other than an agent.

Words are compared without case and punctuation, since Parakeet adds both and
a hand edit often drops them. auto-dictate logs Parakeet's text, and after it
a "cleaned:" line with what it typed where voxtype's cleanup (fillers,
replacements) changed it; that is compared instead, so cleanup's own changes
aren't taken for corrections. --replacements applies the replacements to the
rest too, for logs from before cleanup was logged.

By default dictation is read from the local user journal, so this runs on
framework, where both auto-dictate and the agents run. --dictation takes the
same log as JSON lines from elsewhere, `journalctl -o json` (MESSAGE,
__REALTIME_TIMESTAMP) or `logcli query --output=jsonl` (line, timestamp), for
when the agents run on another host than the dictation.
"""

import argparse
import ast
import difflib
import json
import os
import re
import subprocess
import sys
from collections import defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path

STRING = r"""('(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*")"""
# auto-dictate's verdict line ("... all listed type: 'Hello there.'") and the
# line an utterance's revision logs ("  revised: 'Hello.' -> 'Hello there.'").
TYPED = re.compile(r" type: " + STRING + r"$")
REVISED = re.compile(r"^\s*revised: " + STRING + r" -> " + STRING + r"$")
# What was typed in place of the text before it ("  cleaned: 'Hello.', send").
CLEANED = re.compile(r"^\s*cleaned: " + STRING + r"(?:, send)?$")
EDGE = re.compile(r"^[^\w]+|[^\w]+$")  # punctuation around a word


def parse_time(value):
    if isinstance(value, (int, float)) or value.isdigit():  # journal, in µs
        return datetime.fromtimestamp(int(value) / 1e6, timezone.utc)
    # logcli gives nanoseconds, which fromisoformat doesn't take before 3.11
    value = re.sub(r"(\.\d{6})\d+", r"\1", value.replace("Z", "+00:00"))
    return datetime.fromisoformat(value)


def dictated(lines):
    """(time, text) of everything auto-dictate typed, revisions included."""
    last = None  # held back until a "cleaned:" line can no longer replace it
    for line in lines:
        try:
            record = json.loads(line)
        except ValueError:
            continue
        message = record.get("MESSAGE", record.get("line"))
        stamp = record.get("__REALTIME_TIMESTAMP", record.get("timestamp"))
        if not isinstance(message, str) or stamp is None:
            continue  # journald gives undecodable messages as byte arrays
        if m := CLEANED.match(message):
            if last is not None:
                try:
                    last = last[0], ast.literal_eval(m.group(1))
                except (ValueError, SyntaxError):
                    pass
            continue
        if m := REVISED.match(message):
            text = m.group(2)
        elif m := TYPED.search(message):
            text = m.group(1)
        else:
            continue
        try:
            text = parse_time(stamp), ast.literal_eval(text)
        except (ValueError, SyntaxError):
            continue
        if last is not None:
            yield last
        last = text
    if last is not None:
        yield last


def load_replacements(path):
    """As auto-dictate applies them: ignoring case, between word boundaries,
    longest phrase first."""
    if not path:
        return []
    with open(path, encoding="utf-8") as f:
        table = json.load(f)
    return [
        (re.compile(r"\b" + re.escape(k) + r"\b", re.IGNORECASE), v)
        for k, v in sorted(table.items(), key=lambda kv: -len(kv[0]))
    ]


def replace(text, replacements):
    for pattern, to in replacements:
        text = pattern.sub(lambda _: to, text)
    return text


def journal(since):
    out = subprocess.run(
        [
            "journalctl",
            "--user",
            "--unit=auto-dictate.service",
            "--output=json",
            "--output-fields=MESSAGE,__REALTIME_TIMESTAMP",
            f"--since=-{since}d",
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    return out.stdout.splitlines()


def claude_prompt(record):
    if (
        record.get("type") != "user"
        or record.get("isSidechain")
        or record.get("isMeta")
    ):
        return None
    content = record.get("message", {}).get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list) and all(c.get("type") == "text" for c in content):
        return "\n".join(c.get("text", "") for c in content)
    return None  # tool results, images


def codex_prompt(record):
    payload = record.get("payload") or {}
    if record.get("type") != "response_item" or payload.get("type") != "message":
        return None
    if payload.get("role") != "user":
        return None
    meta = (payload.get("internal_chat_message_metadata_passthrough") or {}).get(
        "content_item_metadata"
    )
    # Codex injects AGENTS.md and environment context as user messages too;
    # where it marks provenance, keep only what the user wrote.
    if meta and any((m.get("provenance") or {}).get("type") != "user" for m in meta):
        return None
    return "\n".join(
        c.get("text", "")
        for c in payload.get("content", [])
        if c.get("type") == "input_text"
    )


def prompts(roots, start):
    """(time, text) of every prompt sent, each once: a resumed session
    copies the history it continues."""
    seen = set()
    for root, extract in roots:
        for path in Path(root).expanduser().glob("**/*.jsonl"):
            try:
                if datetime.fromtimestamp(path.stat().st_mtime, timezone.utc) < start:
                    continue
                f = path.open(encoding="utf-8", errors="replace")
            except OSError:
                continue
            with f:
                for line in f:
                    if '"user"' not in line:
                        continue
                    try:
                        record = json.loads(line)
                        text = extract(record)
                        when = parse_time(record["timestamp"])
                    except (ValueError, KeyError, AttributeError, TypeError):
                        continue
                    if not text or when < start:
                        continue
                    key = (text, when.replace(microsecond=0))
                    if key not in seen:
                        seen.add(key)
                        yield when, text


def words(text):
    raw = text.split()
    return raw, [EDGE.sub("", w).lower() for w in raw]


def correction(heard, sent, context):
    """The one word changed if `heard` appears in `sent` with exactly one
    word replaced by one other, and at least `context` words the same."""
    h_raw, h = words(heard)
    s_raw, s = words(sent)
    ops = difflib.SequenceMatcher(None, h, s, autojunk=False).get_opcodes()
    # What the prompt has before and after the dictated text doesn't count.
    while ops and ops[0][0] == "insert" and ops[0][1] == 0:
        ops.pop(0)
    while ops and ops[-1][0] == "insert" and ops[-1][1] == len(h):
        ops.pop()
    changed = [op for op in ops if op[0] != "equal"]
    if len(changed) != 1:
        return None
    tag, i1, i2, j1, j2 = changed[0]
    if tag != "replace" or i2 - i1 != 1 or j2 - j1 != 1:
        return None
    if sum(op[2] - op[1] for op in ops if op[0] == "equal") < context:
        return None
    before, after = EDGE.sub("", h_raw[i1]), EDGE.sub("", s_raw[j1])
    if not before or not after:
        return None
    return before, after


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument(
        "--dictation",
        metavar="FILE",
        help="auto-dictate's log as JSON lines, '-' for stdin; "
        "default: the local user journal",
    )
    parser.add_argument("--since", type=int, default=30, metavar="DAYS")
    parser.add_argument(
        "--window",
        type=int,
        default=5,
        metavar="MINUTES",
        help="how long before a prompt its dictation may have been typed",
    )
    parser.add_argument(
        "--context",
        type=int,
        default=3,
        metavar="WORDS",
        help="unchanged words a correction needs around it",
    )
    parser.add_argument("--claude", action="append", metavar="DIR")
    parser.add_argument("--codex", action="append", metavar="DIR")
    parser.add_argument(
        "--replacements",
        metavar="FILE",
        help="JSON of the replacements already configured, as auto-dictate takes it",
    )
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    start = datetime.now(timezone.utc) - timedelta(days=args.since)
    if args.dictation is None:
        lines = journal(args.since)
    elif args.dictation == "-":
        lines = sys.stdin
    else:
        lines = open(args.dictation, encoding="utf-8")
    table = load_replacements(args.replacements)
    heard = sorted((t, replace(x, table)) for t, x in dictated(lines) if t >= start)

    claude = args.claude or [
        os.path.join(os.environ.get("CLAUDE_CONFIG_DIR", "~/.claude"), "projects")
    ]
    codex = args.codex or [
        os.path.join(os.environ.get("CODEX_HOME", "~/.codex"), "sessions")
    ]
    roots = [(d, claude_prompt) for d in claude] + [(d, codex_prompt) for d in codex]

    window = timedelta(minutes=args.window)
    found = defaultdict(list)
    for when, text in prompts(roots, start):
        pairs = set()  # a segment and its utterance's revisions repeat a fix
        for t, said in heard:
            if when - window <= t <= when and (
                pair := correction(said, text, args.context)
            ):
                pairs.add((pair[0].lower(), pair[1]))
        for before, after in pairs:
            found[before, after].append({"time": when.isoformat(), "prompt": text})

    ranked = sorted(found.items(), key=lambda kv: -len(kv[1]))
    if args.json:
        json.dump(
            [
                {"heard": b, "sent": a, "count": len(ex), "examples": ex}
                for (b, a), ex in ranked
            ],
            sys.stdout,
            indent=2,
            ensure_ascii=False,
        )
        print()
        return
    if not ranked:
        print(f"No single-word corrections in {len(heard)} dictated texts.")
    for (before, after), examples in ranked:
        print(f"{len(examples):3}  {before!r} -> {after!r}")
        for ex in examples[:3]:
            print(f"       {ex['time'][:16]}  {ex['prompt'][:100]!r}")


main()
