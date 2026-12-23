#!/usr/bin/env python3
"""A stand-in for the camera's Wi-Fi API, for running GR Sync in the simulator.

    python3 tools/fake_camera.py <folder of .JPG files> [port]

Then launch the app with `-cameraHost 127.0.0.1:<port>`. The folder is served as 100RICOH,
along with a .DNG beside each JPEG so the app has something to ignore.

Two faults can be switched on from the environment:
    OUTAGE_AFTER=2        after two photo downloads, answer nothing but 503 for four seconds (once)
    NO_INFO=R0000103.JPG  refuse to describe that file
    DELAY=1.5             take that many seconds over each photo download, like the real Wi-Fi
"""
import json
import os
import subprocess
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FOLDER = sys.argv[1]
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 8765
OUTAGE_AFTER = int(os.environ.get("OUTAGE_AFTER", 0))
NO_INFO = os.environ.get("NO_INFO", "")
DELAY = float(os.environ.get("DELAY", 0))
state = {"downloads": 0, "down_until": 0.0}


def jpegs():
    return sorted(f for f in os.listdir(FOLDER) if f.upper().endswith(".JPG"))


# The camera's own smaller renderings, `?size=thumb` and `?size=view`, made once with sips.
PREVIEW = {"thumb": 160, "view": 1280}
PREVIEWS = tempfile.mkdtemp()


def preview(file, size):
    out = os.path.join(PREVIEWS, size + "-" + os.path.basename(file))
    if not os.path.exists(out):
        subprocess.run(["sips", "-Z", str(PREVIEW[size]), file, "--out", out], capture_output=True, check=True)
    with open(out, "rb") as f:
        return f.read()


class Camera(BaseHTTPRequestHandler):
    def send_json(self, body, status=200):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def send_jpeg(self, data):
        self.send_response(200)
        self.send_header("Content-Type", "image/jpeg")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path, _, query = self.path.partition("?")
        size = dict(p.split("=", 1) for p in query.split("&") if "=" in p).get("size", "full")
        parts = path.strip("/").split("/")
        if time.time() < state["down_until"]:
            return self.send_json({"errCode": 503, "errMsg": "Unavailable"}, 503)
        if path == "/v1/props":
            return self.send_json({"errCode": 200, "errMsg": "OK", "model": "RICOH GR III", "ssid": "GR_FAKE"})
        if path == "/v1/photos":
            files = [n for f in jpegs() for n in (f, f[:-4] + ".DNG")]
            return self.send_json({"errCode": 200, "errMsg": "OK", "dirs": [{"name": "100RICOH", "files": files}]})
        if len(parts) >= 4 and parts[:2] == ["v1", "photos"] and parts[3] in jpegs():
            file = os.path.join(FOLDER, parts[3])
            if parts[4:] == ["info"] and parts[3] == NO_INFO:
                return self.send_json({"errCode": 500, "errMsg": "Error"}, 500)
            if parts[4:] == ["info"]:
                # Minute and second from the file's number, so each photo has its own capture time.
                number = int("".join(c for c in parts[3] if c.isdigit()) or 0)
                return self.send_json({
                    "errCode": 200, "errMsg": "OK", "cameraModel": "RICOH GR III", "dir": parts[2], "file": parts[3],
                    "size": os.path.getsize(file), "datetime": "2026-11-20T10:%02d:%02d" % (number // 60 % 60, number % 60),
                    "orientation": 1, "aspectRatio": "3:2", "av": "2.8", "tv": "1.250", "sv": "200",
                })
            if size in PREVIEW:
                return self.send_jpeg(preview(file, size))
            with open(file, "rb") as f:
                data = f.read()
            time.sleep(DELAY)
            state["downloads"] += 1
            if state["downloads"] == OUTAGE_AFTER:
                state["down_until"] = time.time() + 4
            return self.send_jpeg(data)
        self.send_json({"errCode": 404, "errMsg": "Not Found"}, 404)


ThreadingHTTPServer(("127.0.0.1", PORT), Camera).serve_forever()
