"""Model-free regressions for the T3 coordinator's background wait."""

import argparse
import importlib.util
import json
import time
import unittest
from hashlib import sha256
from pathlib import Path
from unittest.mock import Mock, call

SCRIPT = (
    Path(__file__).resolve().parents[1] / "modules/nixos/coordinator/watch-thread.py"
)
spec = importlib.util.spec_from_file_location("watch_thread", SCRIPT)
watch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(watch)
TASK = "task-id"
STILL_RUNNING = {"timedOut": True, "status": "running"}


def activity(*items, earlier=None, pending=None):
    return {
        "thread": {"pendingRequestCount": len(items) if pending is None else pending},
        "items": [
            {"itemId": name, "type": kind, "status": "waiting", "sourceThreadId": TASK}
            for name, kind in items
        ],
        "earlierPosition": earlier,
    }


def marker(*names):
    return sha256(json.dumps(sorted(names)).encode()).hexdigest()[:16]


class WatchTests(unittest.TestCase):
    def test_accepts_ids_from_web_and_mcp_launches(self):
        uuid = "e2b3e12c-ff97-4050-a753-b4a4757e5b8b"
        for thread_id in (uuid, f"mcp:{uuid}", "mcp:launch:" + "a" * 64):
            self.assertEqual(watch.parse_thread_id(thread_id), thread_id)
        with self.assertRaises(argparse.ArgumentTypeError):
            watch.parse_thread_id("mcp:id; exit 1")

    def run_wait(self, responses, after_pending=None):
        rpc = Mock(side_effect=responses)
        result = watch.wait_for_thread(rpc, TASK, after_pending, time.monotonic() + 2)
        return result, rpc.call_args_list

    def test_nested_work_and_its_continuation_determine_completion(self):
        result, calls = self.run_wait(
            [
                {"timedOut": True, "status": "completed"},
                activity(),
                {
                    "timedOut": False,
                    "status": "completed",
                    "resultRun": {"status": "failed"},
                },
            ]
        )
        self.assertEqual(result, ("failed", None))
        wait = call(
            "t3_thread_wait",
            threadId=TASK,
            timeoutMs=15_000,
            untilDelegatedWorkSettled=True,
        )
        self.assertEqual(
            calls,
            [
                wait,
                call(
                    "t3_thread_read",
                    threadId=TASK,
                    view="activity",
                    limit=20,
                    runLimit=1,
                    maxCharsPerItem=1,
                ),
                wait,
            ],
        )

    def test_question_or_approval_interrupts_the_wait(self):
        for kind in ("approval_request", "user_input_request"):
            with self.subTest(kind=kind):
                result, _ = self.run_wait([STILL_RUNNING, activity(("request", kind))])
                self.assertEqual(result, ("pending_request", marker("request")))

    def test_already_reported_approval_is_skipped_even_when_its_card_is_older(self):
        result, calls = self.run_wait(
            [
                STILL_RUNNING,
                activity(earlier=20, pending=1),
                activity(("approval", "approval_request")),
                {"timedOut": False, "status": "completed"},
            ],
            after_pending=marker("approval"),
        )
        self.assertEqual(result, ("completed", None))
        self.assertEqual(calls[2].kwargs["beforePosition"], 20)

    def test_back_to_back_requests_are_distinct_without_a_zero_count_sample(self):
        result, _ = self.run_wait(
            [
                STILL_RUNNING,
                activity(("first", "approval_request")),
                STILL_RUNNING,
                activity(("second", "user_input_request")),
            ],
            after_pending=marker("first"),
        )
        self.assertEqual(result, ("pending_request", marker("second")))

    def test_idle_thread_does_not_report_completion(self):
        with self.assertRaises(ValueError):
            self.run_wait([{"timedOut": False, "status": "idle"}])

    def test_simultaneous_requests_change_the_marker(self):
        result, _ = self.run_wait(
            [
                STILL_RUNNING,
                activity(("first", "approval_request")),
                STILL_RUNNING,
                activity(
                    ("first", "approval_request"), ("second", "user_input_request")
                ),
            ],
            after_pending=marker("first"),
        )
        self.assertEqual(result, ("pending_request", marker("first", "second")))
