"""Run the app tests on macOS with a small local MP4 (English, then Japanese).

    python3 apple/Scripts/test_playback_acceptance.py /path/to/dual-audio.mp4

Use a short test clip. The server only exposes the two fixture paths on loopback.
The real engine-switch test also needs the project's LibmpvDynamic framework.
"""
import argparse
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import re
import subprocess
import tempfile
from threading import Thread
from urllib.parse import urlsplit


NAMES = ("Orbit.S01E01.mp4", "Orbit.S02E01.mp4")


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, content_type, data, **headers):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def do_PROPFIND(self):
        size = len(self.server.clip)
        items = "".join(
            f"<D:response><D:href>/{name}</D:href><D:propstat><D:prop>"
            f"<D:getcontentlength>{size}</D:getcontentlength>"
            "</D:prop></D:propstat></D:response>" for name in NAMES
        )
        xml = f'<D:multistatus xmlns:D="DAV:">{items}</D:multistatus>'
        self.reply(207, "application/xml", xml.encode())

    def do_GET(self):
        if urlsplit(self.path).path not in {f"/{name}" for name in NAMES}:
            return self.send_error(404)
        clip = self.server.clip
        headers = {"Accept-Ranges": "bytes"}
        if "Range" not in self.headers:
            return self.reply(200, "video/mp4", clip, **headers)
        match = re.fullmatch(r"bytes=(\d+)-(\d*)", self.headers["Range"])
        if not match:
            return self.send_error(416)
        start = int(match[1])
        end = min(int(match[2] or len(clip)), len(clip) - 1)
        if start > end:
            return self.send_error(416)
        headers["Content-Range"] = f"bytes {start}-{end}/{len(clip)}"
        self.reply(206, "video/mp4", clip[start:end + 1], **headers)

    do_HEAD = do_GET


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("clip", type=Path)
    clip = parser.parse_args().clip.resolve(strict=True)
    if not clip.is_file() or not 0 < clip.stat().st_size <= 32 * 1024**2:
        parser.error("Choose a nonempty test clip of at most 32 MiB.")
    with tempfile.TemporaryDirectory() as directory, ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        server.clip = clip.read_bytes()
        for name in NAMES:
            (Path(directory) / name).write_bytes(server.clip)
        env = dict(os.environ, ORBIRAY_TEST_MEDIA_DIR=directory, ORBIRAY_TEST_DAV_PORT=str(server.server_port))
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            return subprocess.call(["swift", "test", "--package-path", "apple"],
                                   cwd=Path(__file__).resolve().parents[2], env=env)
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    raise SystemExit(main())
