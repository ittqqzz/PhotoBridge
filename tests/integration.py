"""Only synthetic files in a fresh directory. No access to the user's Photos library."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
from faults import faulty_link

ROOT = Path(__file__).resolve().parents[1]
LOCAL = ROOT / ".local"
GO = LOCAL / "photobridge"
SWIFT = LOCAL / "offline"


def wait_for(get, timeout=45):
    start = time.monotonic()
    while time.monotonic() - start < timeout:
        value = get()
        if value:
            return value
        time.sleep(0.25)
    raise TimeoutError("test did not reach the expected state")


class Run:
    def __init__(self, mode="offline", folder_case=None):
        self.root = Path(tempfile.mkdtemp(dir=LOCAL, prefix=mode + "-"))
        self.mode = mode
        self.src = self.root / "samples" / ("B 家庭" if folder_case else "A 旅行")
        self.job = self.root / "job"
        self.base = self.root / "receiver"
        self.pair = self.job / "pairing.json"
        self.server = None
        if folder_case:
            assert mode == "simulator" and folder_case in ("mixed", "nested-only", "append")
            subprocess.run(["go", "test", "-count=1", "-run", "^TestPrepareSimulatorFolder$", "./cmd/photobridge"],
                           cwd=ROOT, check=True, env=dict(os.environ, PHOTOBRIDGE_SIM_FIXTURE=str(self.root),
                               PHOTOBRIDGE_APPEND="1" if folder_case == "append" else "0",
                               PHOTOBRIDGE_NESTED_ONLY="1" if folder_case == "nested-only" else "0"))
            self.scan = self.cli("plan")
            assert self.scan["total"] == (0 if folder_case == "nested-only" else 2)
        else:
            subprocess.run([GO, "samples", "--out", self.src.parent], check=True)
            self.scan = self.cli("scan", "--source", self.src, "--mode", mode)
            assert self.scan["total"] == 7 and self.scan["pending"] == 6
        print("Test data", self.root.relative_to(ROOT), flush=True)

    def cli(self, action, *args):
        raw = subprocess.check_output([GO, action, "--job", self.job, *args])
        return json.loads(raw)

    def start(self):
        self.server = subprocess.Popen([GO, "serve", "--job", self.job])
        def ready():
            if self.server.poll() is not None:
                raise RuntimeError("server stopped")
            return self.pair.exists()
        wait_for(ready, 5)

    def stop(self):
        if self.server and self.server.poll() is None:
            self.server.terminate()
            self.server.wait(timeout=10)

    def __enter__(self):
        self.start()
        return self

    def __exit__(self, *_):
        self.stop()

    def offline(self, fault="none", code=0, base=None):
        proc = subprocess.run([SWIFT, base or self.base, self.pair, fault], timeout=50)
        assert proc.returncode == code, proc.returncode

    def assets(self):
        return sorted((self.base / "files").glob("*.asset"))

    def report(self):
        return self.cli("report", "--paths")

    def check(self, command, bad_attempt=1, folder_count=None):
        result = self.report()
        assert result["mode"] == self.mode and result["completedCommand"] == command
        count = 5 if folder_count is None else folder_count
        assert result["pending"] == 0 and len(result["albums"]) == 1
        assert result["verified"] == (count if self.mode == "simulator" else 0)
        assert result["simulated"] == (count if self.mode == "offline" else 0)
        if folder_count is None:
            assert result["total"] == 7 and result["failed"] == 2
            assert result["reasons"] == {"bad_image": 1, "unsupported": 1}
        else:
            assert result["total"] == count and result["failed"] == 0
            expected_files = {"海边.jpg", "合照.png"} if count else set()
            assert {entry["path"] for entry in result.get("items", [])} == expected_files
        assert [[n["title"] for n in route] for route in result["routes"].values()] == [[self.src.name]]
        if count == 0:
            return set()
        targets, assets = {}, set()
        for entry in result["items"]:
            if entry.get("reason") == "bad_image":
                assert entry["attempt"] == bad_attempt
            if entry["status"] == "failed":
                continue
            data = (self.src / entry["path"]).read_bytes()
            expected = {"sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}
            assert entry["source"] == entry["stage"] == entry["library"] == expected
            assert entry["member"] and entry["originalName"] and entry["album"] == entry["target"]
            assets.add(entry["asset"])
            targets.setdefault(entry["target"], []).append(entry["path"])
        assert len(assets) == count and sorted(map(len, targets.values())) == [count]
        physical_albums = {e["collectionIDs"][-1] for e in result["items"] if e["status"] != "failed"}
        assert len(physical_albums) == 1
        assert all(Path(p).name == p for paths in targets.values() for p in paths)
        assert set(targets) == set(result["routes"])
        return assets


def main():
    with Run() as test:
        test.offline("interrupt", 86)
        assets = test.assets()
        assert len(assets) == 1 and test.cli("status")["simulated"] == 0
        test.stop()
        test.start()
        # The same data in another installation cannot safely establish ownership.
        test.offline(code=1, base=test.root / "other-installation")
        test.offline("readback")
        progress = test.cli("status")
        assert progress["reasons"] == {"bad_image": 1, "unsupported": 1, "readback_mismatch": 1}, progress
        assert progress["pending"] == 1 and progress["simulated"] == 4
        original = test.assets()
        assert len(original) == 5 and assets[0] in original
        test.cli("resume")
        test.offline("membership")
        assert test.cli("status")["reasons"]["membership"] == 1
        command = test.cli("resume")["id"]
        test.offline()
        ids = test.check(command)
        command = test.cli("retry")["id"]
        test.offline()
        assert test.check(command, 2) == ids
        assert test.assets() == original
        print("PASS interrupt, server restart, binding, readback mismatch, album mismatch, resume, retry")

    with Run() as test:
        path = test.src / "海边.jpg"
        data = path.read_bytes()
        path.write_bytes(bytes([data[0] ^ 1]) + data[1:])
        test.offline()
        status = test.cli("status")
        assert status["simulated"] == 4 and status["reasons"]["source_changed"] == 1, status
        path.write_bytes(data)
        command = test.cli("retry")["id"]
        test.offline()
        test.check(command, 2)
        assert len(test.assets()) == 5
        print("PASS changed source, failure isolation, restore, retry")

    with Run() as test:
        with faulty_link(test, "stage"):
            test.offline()
        assert test.cli("status")["reasons"]["stage_mismatch"] == 1
        assert len(test.assets()) == 4
        command = test.cli("retry")["id"]
        test.offline()
        test.check(command, 2)
        print("PASS changed byte in transit rejected before import, clean retry")

    with Run() as test:
        with faulty_link(test, "lost_reply"):
            test.offline(code=1)
        original = test.assets()
        assert len(original) == 1 and test.cli("status")["simulated"] == 1
        test.stop()
        test.start()
        test.offline()
        test.check(test.scan["job"])
        assert len(test.assets()) == 5 and original[0] in test.assets()
        print("PASS missing reply after receipt commit, restart, idempotent replay")

    with Run() as test:
        test.offline("unknown_id", 86)
        assert len(test.assets()) == 1
        test.offline()
        assets = test.assets()
        assert len(assets) == 5
        for command in ("resume", "retry"):
            test.cli(command)
            test.offline()
            status = test.cli("status")
            assert status["pending"] == 1 and status["reasons"]["unresolved"] == 1
            assert status["simulated"] == 4 and test.assets() == assets
        print("PASS unknown asset ID remains pending across resume and retry, no duplicate")


if __name__ == "__main__":
    main()
