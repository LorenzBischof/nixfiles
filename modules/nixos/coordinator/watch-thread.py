"""Wait for a T3 thread, on this machine or a linked one, from a background command."""

import argparse
import contextlib
import json
import os
import re
import signal
import subprocess
import time
from hashlib import sha256
from pathlib import Path
from urllib.parse import urlsplit


def t3(*arguments, **options):
    return subprocess.check_output(
        ["t3", *arguments], stderr=subprocess.DEVNULL, **options
    )


@contextlib.contextmanager
def local_mcp(base_dir):
    runtime = json.loads((base_dir / "userdata/server-runtime.json").read_text())
    os.kill(runtime["pid"], 0)
    origin = urlsplit(runtime["origin"])
    if (
        origin.scheme != "http"
        or not origin.hostname
        or origin.username
        or not origin.port
    ):
        raise ValueError("Invalid local T3 origin")

    def auth(action, *arguments):
        return t3(
            "auth",
            "session",
            action,
            "--base-dir",
            str(base_dir),
            *arguments,
            timeout=15,
        )

    # Use the host owner's CLI to issue only MCP's read-only scope.
    session = json.loads(
        auth(
            "issue",
            "--scope",
            "orchestration:read",
            "--subject",
            "mcp-client",
            "--ttl",
            "1h",
            "--label",
            "Coordinator background wait",
            "--json",
        )
    )
    try:
        env = {
            **os.environ,
            "T3_ACP_MCP_ENDPOINT": f"http://{origin.netloc}/mcp",
            "T3_ACP_MCP_AUTHORIZATION": "Bearer " + session["token"],
        }

        def call(tool, **arguments):
            # Use T3's own MCP client so it handles negotiation and teardown.
            result = json.loads(
                t3(
                    "acp-mcp-call",
                    tool,
                    "-",
                    input=json.dumps(arguments).encode(),
                    env=env,
                    timeout=25,
                )
            )
            if result.get("isError"):
                raise ValueError(f"T3 could not run {tool}")
            return result["structuredContent"]

        yield call
    finally:
        auth("revoke", session["sessionId"])


TERMINAL = {"completed", "failed", "cancelled", "interrupted", "rolled_back"}


def pending_requests_marker(call, thread_id):
    page = {}
    request_ids = set()
    while True:
        result = call(
            "t3_thread_read",
            threadId=thread_id,
            view="activity",
            limit=20,
            runLimit=1,
            maxCharsPerItem=1,
            **page,
        )
        count = result["thread"]["pendingRequestCount"]
        if count == 0:
            return None
        request_ids.update(
            item["itemId"]
            for item in result["items"]
            if item["sourceThreadId"] == thread_id
            and item["type"] in {"approval_request", "user_input_request"}
            and item["status"] in {"waiting", "pending"}
        )
        if len(request_ids) == count:
            # Hash the set so a new or resolved request changes the marker.
            return sha256(json.dumps(sorted(request_ids)).encode()).hexdigest()[:16]
        earlier = result.get("earlierPosition")
        if earlier is None:
            # Request and timeline projections can briefly disagree.
            return None
        page = {"beforePosition": earlier}


def wait_for_thread(call, thread_id, after_pending, deadline):
    while time.monotonic() < deadline:
        waited = call(
            "t3_thread_wait",
            threadId=thread_id,
            timeoutMs=15_000,
            untilDelegatedWorkSettled=True,
        )
        if not waited["timedOut"]:
            status = (waited.get("resultRun") or waited)["status"]
            if status in TERMINAL:
                return status, None
            raise ValueError("Thread has no run to watch")

        marker = pending_requests_marker(call, thread_id)
        if marker is not None and marker != after_pending:
            return "pending_request", marker
    return None, None


def parse_environment_id(value):
    if not re.fullmatch(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", value):
        raise argparse.ArgumentTypeError("expected a T3 environment ID")
    return value


def parse_thread_id(value):
    # T3 also returns namespaced IDs for threads launched through MCP.
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9:_-]*", value):
        raise argparse.ArgumentTypeError("expected a T3 thread ID")
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("thread_id", type=parse_thread_id)
    parser.add_argument("--after-pending", metavar="REQUEST_MARKER")
    parser.add_argument(
        "--environment",
        metavar="ENVIRONMENT_ID",
        type=parse_environment_id,
        help="a linked machine's environment ID, for a thread there",
    )
    args = parser.parse_args()
    thread_id = args.thread_id
    base_dir = Path(os.environ.get("T3CODE_HOME") or Path.home() / ".t3").expanduser()
    try:
        # Renew connections for long jobs with a fresh scoped session.
        while True:
            with local_mcp(base_dir) as local_call:
                # The local server relays the calls to a linked machine. It
                # rejects its own ID, so only another machine's is passed.
                def call(tool, **arguments):
                    if args.environment:
                        arguments["environmentId"] = args.environment
                    return local_call(tool, **arguments)

                status, marker = wait_for_thread(
                    call, thread_id, args.after_pending, time.monotonic() + 50 * 60
                )
            if status is not None:
                print(
                    f"coordinator-watch {thread_id} {status}"
                    + (f" {marker}" if marker else "")
                )
                break
    except (
        OSError,
        ValueError,
        KeyError,
        TypeError,
        subprocess.SubprocessError,
    ):
        # Errors from subprocesses and RPC can contain credentials or thread text.
        print(f"coordinator-watch {thread_id} watch_failed")
        return 1
    return 0


def terminate(signum, _frame):
    # Unwind the session context on cancellation, as well as on normal exit.
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, terminate)
    raise SystemExit(main())
