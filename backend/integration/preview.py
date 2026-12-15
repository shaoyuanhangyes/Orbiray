"""Verify the exact bundled helper without touching the user's database or port."""
import contextlib
import http.client
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import uuid


@contextlib.contextmanager
def running(binary, home):
    env = dict(os.environ, HOME=str(home), ORBIRAY_DATABASE_URL="invalid",
               ORBIRAY_BIND="invalid", ORBIRAY_JWT_SECRET=str(uuid.uuid4()))
    with subprocess.Popen([binary, "--local-preview", "--port", "0"], env=env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        try:
            assert select.select([child.stdout], [], [], 10)[0], "startup timed out"
            header = child.stdout.readline().decode().strip()
            assert header.startswith("Orbiray listening on 127.0.0.1:")
            port = int(header.rsplit(":", 1)[1])

            def request(path, token=None, payload=None, method=None):
                headers = {"Content-Type": "application/json"}
                if token:
                    headers["Authorization"] = "Bearer " + token
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
                try:
                    conn.request(method or ("POST" if payload else "GET"),
                                 "/api/v1/" + path, json.dumps(payload) if payload else None, headers)
                    response = conn.getresponse()
                    assert response.status == 200, (path, response.status)
                    return json.load(response)
                finally:
                    conn.close()

            yield request, port
        finally:
            child.stdin.close()
            try:
                assert child.wait(timeout=5) == 0, "preview helper failed"
            except subprocess.TimeoutExpired:
                child.kill()
                raise


def expect_failure(binary, home, port):
    result = subprocess.run([binary, "--local-preview", "--port", str(port)],
                            env=dict(os.environ, HOME=str(home)), stdin=subprocess.DEVNULL,
                            capture_output=True, timeout=5)
    assert result.returncode != 0 and not result.stdout


def check(binary):
    with tempfile.TemporaryDirectory(prefix="Orbiray test #") as home:
        with running(binary, home) as (api, port):
            # A second helper must not touch its data directory if binding fails.
            other = Path(home) / "second"
            expect_failure(binary, other, port)
            assert not other.exists()
            tokens = api("auth/register", payload={"username": str(uuid.uuid4()),
                                                   "password": str(uuid.uuid4())})
            token = tokens["access_token"]
            source = api("sources", token, {"name": "Synthetic", "protocol": "local",
                                            "host": "", "root_path": "/"})
            scan = "sources/" + source["id"] + "/scan"
            batch = {"files": [{"relative_path": "Synthetic.2025.mp4"}]}
            assert api(scan, token, batch)["added"] == 1
            file_id = api("library/home", token)["movies"][0]["file_id"]
            api("progress/" + file_id, token, {"position_sec": 90, "duration_sec": 270,
                "is_watched": False, "base_revision": 0, "event_id": str(uuid.uuid4())}, "PUT")
        root = Path(home) / "Library/Application Support/Orbiray/Preview"
        assert root.stat().st_mode & 0o077 == 0
        assert (root / "signing.key").stat().st_mode & 0o077 == 0
        assert (root / "library.sqlite").is_file()
        with running(binary, home) as (api, _):
            assert api(scan, token, batch)["unchanged"] == 1
            fresh = api("auth/refresh", payload={"refresh_token": tokens["refresh_token"]})
            card, = api("library/home", fresh["access_token"])["continue_watching"]
            assert card["file_id"] == file_id and card["progress"]["position_sec"] == 90
        key = root / "signing.key"
        key.chmod(0o644)
        expect_failure(binary, home, 0)
        key.chmod(0o600)
        key.write_bytes(b"broken")
        expect_failure(binary, home, 0)
        assert key.read_bytes() == b"broken"
    print("PASS preview EOF, port conflict, private key checks, restart, token refresh, rescan and resume")


if __name__ == "__main__":
    if len(sys.argv) == 2:
        check(sys.argv[1])
    else:
        with tempfile.TemporaryDirectory() as root, running(sys.argv[1], root) as (_, port):
            env = dict(os.environ, ORBIRAY_DEBUG_API_BASE_URL=f"http://127.0.0.1:{port}/api/v1")
            subprocess.run([sys.argv[2]], env=env, check=True, cwd=root, timeout=60)
