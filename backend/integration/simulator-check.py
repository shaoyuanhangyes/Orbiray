"""Use temporary simulators and a disposable loopback library for progress handoff."""
import json
import os
from pathlib import Path
import platform
import subprocess
import tempfile
import uuid

from preview import running

os.environ.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
backend = Path(__file__).resolve().parents[1]
helper = backend / "target/preview/Orbiray.app/Contents/Helpers/media-server"
sources = backend.parent / "apple/Packages/NetworkClient/Sources/NetworkClient"


def simctl(*args):
    return subprocess.check_output(["xcrun", "simctl", *args], text=True).strip()


def run_device(folder, system, sdk, model):
    runtimes = json.loads(simctl("list", "runtimes", "--json"))["runtimes"]
    available = [r for r in runtimes if r["isAvailable"] and r["name"].startswith(system + " ")]
    if not available:
        raise RuntimeError(f"Install the {system} simulator runtime before running this test")
    runtime = max(available, key=lambda r: tuple(map(int, r["version"].split("."))))
    target = f"{platform.machine()}-apple-{system.lower()}17.0-simulator"
    output = folder / system
    output.mkdir()
    compiler = ["xcrun", "--sdk", sdk, "swiftc", "-target", target, "-parse-as-library"]
    obj = output / "NetworkClient.o"
    subprocess.run([*compiler, "-whole-module-optimization", "-emit-object", "-emit-module",
                    "-module-name", "NetworkClient", "-emit-module-path", output / "NetworkClient.swiftmodule",
                    *sorted(sources.glob("*.swift")), "-o", obj], check=True)
    runner = output / "check"
    subprocess.run([*compiler, "-I", output, obj, backend / "integration/SimulatorCheck.swift",
                    "-o", runner], check=True)
    device = simctl("create", "Orbiray-" + uuid.uuid4().hex[:8],
                    "com.apple.CoreSimulator.SimDeviceType." + model, runtime["identifier"])
    try:
        simctl("boot", device)
        subprocess.run(["xcrun", "simctl", "bootstatus", device], check=True,
                       stdout=subprocess.DEVNULL, timeout=180)
        subprocess.run(["xcrun", "simctl", "spawn", device, runner, folder / "fixture.json"],
                       check=True, timeout=60)
        print("PASS", runtime["name"], "Swift NetworkClient progress read and write", flush=True)
    finally:
        subprocess.run(["xcrun", "simctl", "shutdown", device], check=False)
        simctl("delete", device)


def main():
    with tempfile.TemporaryDirectory() as home, running(helper, home) as (api, port):
        credentials = {"username": str(uuid.uuid4()), "password": str(uuid.uuid4())}
        token = api("auth/register", payload=credentials)["access_token"]
        source = api("sources", token, {"name": "Fixture", "protocol": "local", "host": "", "root_path": "/"})
        api("sources/" + source["id"] + "/scan", token, {"files": [{"relative_path": "Synthetic.mp4"}]})
        file = api("library/home", token)["movies"][0]["file_id"]
        api("progress/" + file, token, {"position_sec": 90, "duration_sec": 300, "is_watched": False,
                                       "base_revision": 0, "event_id": str(uuid.uuid4())}, "PUT")
        folder = Path(home)
        with (folder / "fixture.json").open("x") as fixture:
            os.fchmod(fixture.fileno(), 0o600)
            json.dump(dict(credentials, base=f"http://127.0.0.1:{port}/api/v1", file=file), fixture)
        run_device(folder, "iOS", "iphonesimulator", "iPhone-17")
        run_device(folder, "tvOS", "appletvsimulator", "Apple-TV-4K-3rd-generation-1080p")
        final = api("progress/" + file, token)
        assert final["revision"] == 3 and final["position_sec"] == 150
        print("PASS macOS host 90s -> iOS 120s -> tvOS 150s -> macOS host revision 3")


if __name__ == "__main__":
    main()
