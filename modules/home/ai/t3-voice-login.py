"""Log auto-dictate's voice mode in to T3 Code's MCP endpoint.

T3 runs an OAuth server for its MCP endpoint: this registers a client,
opens T3's approval page in the browser, takes the code on a loopback
redirect and saves the token for auto-dictate, readable by the user alone.
The token lasts 30 days, and T3 offers no refresh: run this again when voice
mode says the login expired.

Usage: t3-voice-login [TOKEN_FILE]
"""

import base64
import hashlib
import http.server
import json
import os
import secrets
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

BASE = "http://127.0.0.1:3773"
SCOPE = "orchestration:read orchestration:operate"
state_home = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state"))
token_file = (
    Path(sys.argv[1])
    if len(sys.argv) > 1
    else state_home / "auto-dictate/t3-token.json"
)


def post(path, data, form=False):
    if form:
        body, kind = (
            urllib.parse.urlencode(data).encode(),
            "application/x-www-form-urlencoded",
        )
    else:
        body, kind = json.dumps(data).encode(), "application/json"
    request = urllib.request.Request(BASE + path, body, {"content-type": kind})
    try:
        with urllib.request.urlopen(request, timeout=10) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        sys.exit(f"{path}: {e.code} {e.read().decode()[:300]}")
    except OSError as e:
        sys.exit(f"T3 Code isn't reachable at {BASE}: {e}")


result = {}


class Callback(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        result.update({k: v[0] for k, v in query.items()})
        self.send_response(200)
        self.send_header("content-type", "text/plain")
        self.end_headers()
        self.wfile.write(b"Voice mode is logged in to T3 Code; this tab can close.")

    def log_message(self, *a):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Callback)
redirect = f"http://127.0.0.1:{server.server_port}/callback"
client = post(
    "/oauth/mcp/register",
    {
        "client_name": "auto-dictate voice mode",
        "redirect_uris": [redirect],
        "grant_types": ["authorization_code"],
        "response_types": ["code"],
        "token_endpoint_auth_method": "none",
        "scope": SCOPE,
    },
)
verifier = secrets.token_urlsafe(48)
challenge = (
    base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest())
    .rstrip(b"=")
    .decode()
)
state = secrets.token_urlsafe(16)
url = (
    BASE
    + "/oauth/mcp/authorize?"
    + urllib.parse.urlencode(
        {
            "response_type": "code",
            "client_id": client["client_id"],
            "redirect_uri": redirect,
            "scope": SCOPE,
            "state": state,
            "code_challenge": challenge,
            "code_challenge_method": "S256",
            "resource": BASE + "/mcp",
        }
    )
)
print(f"Approve voice mode in T3 Code: {url}", flush=True)
subprocess.run(["xdg-open", url], check=False)
while "code" not in result and "error" not in result:
    server.handle_request()
if "error" in result:
    sys.exit(f"not approved: {result.get('error_description', result['error'])}")
if result.get("state") != state:
    sys.exit("the approval came back for another request")
token = post(
    "/oauth/mcp/token",
    {
        "grant_type": "authorization_code",
        "code": result["code"],
        "redirect_uri": redirect,
        "client_id": client["client_id"],
        "code_verifier": verifier,
        "resource": BASE + "/mcp",
    },
    form=True,
)
token_file.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
fd = os.open(token_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.fchmod(fd, 0o600)  # O_CREAT's mode only applies to a new file
with os.fdopen(fd, "w") as f:
    json.dump(token, f)
print(f"Saved to {token_file}, valid for {token.get('expires_in', 0) // 86400} days.")
