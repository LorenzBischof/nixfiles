"""Serve an esp32-photoframe in URL mode one Immich favourite per request.

GET /frame.jpg with "Authorization: Bearer TOKEN" picks a favourite not shown in
the current round and returns it as a JPEG cropped and scaled to the panel's
X-Display-Width x X-Display-Height (swapped for X-Display-Orientation
portrait); the frame dithers it. A round ends when
every favourite has been shown; the next one starts with all of them again,
except the last picture. Requests are handled one at a time.

Environment: IMMICH_URL, PORT, STATE_DIRECTORY, CREDENTIALS_DIRECTORY (files
immich-api-key and frame-token).
"""

import hmac, http.server, io, json, os, pathlib, random, urllib.request
from PIL import Image, ImageOps

IMMICH = os.environ["IMMICH_URL"].rstrip("/")
creds = pathlib.Path(os.environ["CREDENTIALS_DIRECTORY"])
API_KEY = (creds / "immich-api-key").read_text().strip()
TOKEN = (creds / "frame-token").read_text().strip().encode()
STATE = pathlib.Path(os.environ["STATE_DIRECTORY"]) / "shown.json"


def immich(path, body=None):
    req = urllib.request.Request(
        IMMICH + path,
        data=None if body is None else json.dumps(body).encode(),
        headers={"x-api-key": API_KEY, "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read()


def favourites():
    ids, cursor = [], None
    while True:
        body = {
            "filter": {
                "isFavorite": {"eq": True},
                "type": {"eq": "IMAGE"},
                "visibility": {"in": ["timeline", "archive"]},
                "trashedAt": {"eq": None},
            },
            "size": 1000,
        }
        if cursor:
            body["cursor"] = cursor
        page = json.loads(immich("/api/search/metadata", body))["assets"]
        ids += [a["id"] for a in page["items"]]
        cursor = page.get("nextCursor")
        if not cursor:
            return ids


def pick():
    favs = favourites()
    if not favs:
        raise LookupError("no favourites")
    try:
        state = json.loads(STATE.read_text())
    except (FileNotFoundError, ValueError):
        state = {"shown": []}
    shown = [i for i in state["shown"] if i in set(favs)]
    left = [i for i in favs if i not in set(shown)]
    if not left:  # new round; do not start it with the picture just shown
        last = shown[-1:]
        shown, left = [], [i for i in favs if i not in last] or favs
    choice = random.choice(left)
    return choice, shown + [choice]


def frame(size):
    asset, shown = pick()
    im = Image.open(io.BytesIO(immich(f"/api/assets/{asset}/thumbnail?size=preview")))
    im = ImageOps.fit(ImageOps.exif_transpose(im).convert("RGB"), size, Image.LANCZOS)
    out = io.BytesIO()
    im.save(out, "JPEG", quality=92)
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps({"shown": shown}))
    tmp.replace(STATE)  # only a picture that could be served counts as shown
    print(f"frame: {asset}, {len(shown)} shown this round", flush=True)
    return asset, out.getvalue()


def size(headers):
    try:
        w, h = int(headers["X-Display-Width"]), int(headers["X-Display-Height"])
    except (TypeError, ValueError):
        w, h = 800, 480
    if not (0 < w <= 4096 and 0 < h <= 4096):
        w, h = 800, 480
    portrait = headers.get("X-Display-Orientation") == "portrait"
    return (min(w, h), max(w, h)) if portrait else (max(w, h), min(w, h))


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/frame.jpg":
            return self.send_error(404)
        auth = self.headers.get("Authorization", "").encode()
        if not hmac.compare_digest(auth, b"Bearer " + TOKEN):
            return self.send_error(401)
        battery = self.headers.get("X-Battery-Percentage")
        if battery:
            print(f"battery: {battery[:3]}%", flush=True)
        try:
            asset, data = frame(size(self.headers))
        except Exception as e:
            print(f"frame failed: {e!r}", flush=True)
            return self.send_error(502)
        self.send_response(200)
        self.send_header("Content-Type", "image/jpeg")
        self.send_header("X-Image-Id", asset)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


if __name__ == "__main__":
    http.server.HTTPServer(
        ("127.0.0.1", int(os.environ["PORT"])), Handler
    ).serve_forever()
