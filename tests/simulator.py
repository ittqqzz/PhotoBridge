"""Run only in a disposable, newly created iPhone simulator with generated samples."""
import argparse
import json
from contextlib import contextmanager
from pathlib import Path
import shutil
import subprocess
import uuid
import time
from integration import GO, LOCAL, ROOT, Run, wait_for
from usb import Cable

BUNDLE = "local.photobridge.receiver"


def sim(*args):
    return subprocess.check_output(["xcrun", "simctl", *args], text=True, timeout=180).strip()

@contextmanager
def transfer(usb, container, udid, folder_case=None):
    test = Run("simulator", folder_case)
    test.folder_case = folder_case
    action = "--audit" if folder_case else "--interrupt-after-write"
    continue_batch = usb and folder_case in ("nested-only", "append")
    if folder_case and not continue_batch:
        sim("terminate", udid, BUNDLE)
    if usb:
        # The test socket replaces only the hardware daemon and physical cable.
        # Both peers use the production USB channel and real PhotoKit.
        path = container / "Library/Application Support/usb.key"
        if not continue_batch:
            sim("launch", udid, BUNDLE, action, "--test-usb", "--test-wifi")
        wait_for(path.exists, 20)
        key = path.read_bytes()
        assert len(key) == 16
        with Cable(test, 29843) as cable:
            once = bool(folder_case)
            cable.start(key, once=once)
            test.cable = cable
            test.test_key = key
            yield test, ["--test-usb", "--test-wifi"]
            assert cable.connections >= (1 if folder_case else 2)
    else:
        with test:
            shutil.copyfile(test.pair, container / "Documents/pairing.json")
            sim("launch", udid, BUNDLE, action)
            yield test, []


def check_pass(test, docs, before, command, attempt=1, folder_count=None):
    audit = docs / (command + ".json")
    wait_for(audit.exists, 90)
    assets = test.check(command, attempt, folder_count)
    after = json.loads(audit.read_text())
    reused = 1 if test.folder_case == "append" else 0
    assert test.report().get("reused", 0) == reused
    assert after["images"] - before["images"] == len(assets) - reused, (before, after)
    assert after["collections"] - before["collections"] == (0 if test.folder_case in ("append", "nested-only") else 1), (before, after)
    return assets, after


def save_report(test):
    (test.root / "report.json").write_text(
        json.dumps(test.report(), ensure_ascii=False, indent=2) + "\n"
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--usb", action="store_true", help="use private usbmuxd test socket")
    args = parser.parse_args()
    runtimes = json.loads(sim("list", "runtimes", "-j"))["runtimes"]
    available = [r for r in runtimes if r["name"].startswith("iOS ") and r["isAvailable"]
                 and int(r["version"].split(".")[0]) >= 17]
    if not available:
        raise RuntimeError("iOS 17+ simulator runtime missing")
    runtime = max(available, key=lambda r: tuple(map(int, r["version"].split("."))))
    model = "iPhone-17" if int(runtime["version"].split(".")[0]) >= 26 else "iPhone-15"
    udid = str(uuid.UUID(sim("create", "PhotoBridge-" + uuid.uuid4().hex[:8],
                             "com.apple.CoreSimulator.SimDeviceType." + model, runtime["identifier"]))).upper()
    print("New isolated simulator", runtime["name"], model, flush=True)
    try:
        sim("bootstatus", udid, "-b")
        # On iOS 26 the privacy command can return success while PhotoKit
        # still asks for full access. Exercise the actual system prompt.
        log = LOCAL / "simulator-build.log"
        with log.open("w") as output:
            result = subprocess.run([
                "xcodebuild", "test", "-project", ROOT / "ios/PhotoBridge.xcodeproj",
                "-scheme", "PhotoBridge", "-configuration", "Debug",
                "-destination", "platform=iOS Simulator,id=" + udid,
                "-derivedDataPath", LOCAL / "DerivedData", "-parallel-testing-enabled", "NO",
                "-only-testing:PhotoBridgeUITests/AuthorizationTests/testAuthorizeDisposableSimulator",
            ], stdout=output, stderr=subprocess.STDOUT, timeout=300)
        if result.returncode:
            raise RuntimeError("Simulator authorization failed, see .local/simulator-build.log")
        container = Path(sim("get_app_container", udid, BUNDLE, "data"))
        docs = container / "Documents"
        assert json.loads((docs / "authorized.json").read_text()) is True
        print("PASS PhotoKit read/write authorization", flush=True)
        with transfer(args.usb, container, udid) as (test, flags):
            job_id = test.scan["job"]
            state = container / "Library/Application Support" / job_id
            try:
                wait_for(lambda: (state / "interrupt.json").exists(), 45)
                assert test.cli("status")["verified"] == 0
                before = json.loads((docs / "before.json").read_text())
                print("PASS interrupted after PhotoKit commit before receipt", flush=True)
                sim("launch", "--terminate-running-process", udid, BUNDLE, "--audit", *flags)
                original, after = check_pass(test, docs, before, job_id)
                assert check_pass(test, docs, before, test.cli("resume")["id"]) == (original, after)
                assert check_pass(test, docs, before, test.cli("retry")["id"], 2) == (original, after)
                save_report(test)
                print("PASS PhotoKit 5 verified, 2 expected failures, resume and retry added 0 duplicates")
            except Exception:
                checkpoint = docs / "checkpoint.json"
                print("Checkpoint", checkpoint.read_text() if checkpoint.is_file() else "missing", flush=True)
                print("Status", test.cli("status"), flush=True)
                print("Journal entries", len(list(state.glob("*"))), flush=True)
                sim("io", udid, "screenshot", test.root / "test-screen.png")
                raise
        if args.usb:
            # A long-running sender may also disconnect normally after success.
            time.sleep(4.5)
            assert json.loads((docs / "checkpoint.json").read_text()) == "pass_complete"
            print("PASS idle disconnect preserves last acknowledged result", flush=True)
        for case, count in [("mixed", 2), ("nested-only", 0), ("append", 2)]:
            before = after
            with transfer(args.usb, container, udid, case) as (test, _):
                assets, after = check_pass(test, docs, before, test.scan["job"], folder_count=count)
                if args.usb:
                    assert test.server.wait(timeout=10) == 0
                    time.sleep(5)
                    assert json.loads((docs / "checkpoint.json").read_text()) == "pass_complete"
                    state = container / "Library/Application Support" / test.scan["job"]
                    events = [json.loads(line)["event"] for line in (state / "events.jsonl").read_text().splitlines()]
                    assert events[-1] == "session_closed" and "connection_interrupted" not in events
                    print("PASS one-shot receiver still complete after two polling periods", flush=True)
                retry = test.cli("retry")["id"]
                if args.usb:
                    test.cable.start(test.test_key, once=True)
                assert check_pass(test, docs, before, retry, folder_count=count) == (assets, after)
                save_report(test)
                if args.usb:
                    assert test.server.wait(timeout=10) == 0
                    time.sleep(4.5)
                    assert json.loads((docs / "checkpoint.json").read_text()) == "pass_complete"
                    sim("io", udid, "screenshot", test.root / "receiver.png")
                summary = json.loads((container / "Library/Application Support" / test.scan["job"] / "summary.json").read_text())
                if case == "mixed":
                    original_album = summary["collection"]
                    original_assets = assets
                else:
                    assert summary["collection"] == original_album
                if case == "append":
                    if args.usb:
                        # Query a missing collection ID inside this disposable app only.
                        # No deletes or edits in Photos, even in the test application.
                        node_file = next(state.glob("node-*"))
                        prior = node_file.read_bytes()
                        previous_command = test.report()["completedCommand"]
                        try:
                            node_file.write_text(json.dumps({"id": str(uuid.uuid4()).upper() + "/L0/040"}))
                            test.cli("resume")
                            test.cable.start(test.test_key, once=True)
                            assert test.server.wait(timeout=40) == 12
                            wait_for(lambda: json.loads((docs / "checkpoint.json").read_text()) == "history_changed", 10)
                            assert test.report()["completedCommand"] == previous_command
                            assert any(json.loads(line)["event"] == "history_changed" for line in
                                       (test.job / "events.jsonl").read_text().splitlines())
                        finally:
                            node_file.write_bytes(prior)
                        resume = test.cli("resume")["id"]
                        test.cable.start(test.test_key, once=True)
                        assert check_pass(test, docs, before, resume, folder_count=count) == (assets, after)
                        assert test.server.wait(timeout=10) == 0
                        print("PASS stale PhotoKit album ID stops before writes, intact binding resumes", flush=True)
                    assert len(assets & original_assets) == 1
                    assert summary["reused"] == 1
                    assert len(after["members"][original_album]) == 3
                    assert set(after["members"][original_album]) == assets | original_assets
                    assert before["members"].keys() == after["members"].keys()
                    for album, members in before["members"].items():
                        assert set(members) <= set(after["members"][album])
                print(f"PASS PhotoKit {case}: B 家庭, net added {after['images'] - before['images']} images, original assets intact, retry unchanged", flush=True)
        summaries = [json.loads(path.read_text()) for path in (container / "Library/Application Support").glob("*/summary.json")]
        assert len(summaries) == 4 and sum(row["verified"] for row in summaries) == 9
        assert sum(row["failed"] for row in summaries) == 1
        assert all(row["finished"] for row in summaries)
        assert len(set(row["collection"] for row in summaries)) == 2
        assert sum(row["verified"] - row.get("reused", 0) for row in summaries) == 8
        print("PASS 2 albums, 8 new images, 1 matched original, no extra copies", flush=True)
        if args.usb:
            # Run the real second listener, derivation, receiver and PhotoKit.
            # Force a loopback address and simulator-only job (never LAN/real iPhone).
            radio = Run("simulator", "mixed")
            keyfile = radio.root / "synthetic.key"
            keyfile.write_text(test.test_key.hex())
            keyfile.chmod(0o600)
            peer = json.loads((test.job / "usb-device.json").read_text())
            flags = ["--wifi", "127.0.0.1", "--test-wifi", "--key", str(keyfile), "--device", peer]
            def probe(size):
                return json.loads(subprocess.check_output([GO, "probe", *flags, "--required", str(size)], timeout=15))
            wrong = radio.root / "unpaired.key"
            wrong.write_text(bytes(16).hex())
            wrong.chmod(0o600)
            bad = subprocess.run([GO, "probe", *flags, "--key", wrong], capture_output=True, timeout=15)
            assert bad.returncode == 13 and not bad.stdout
            result = probe(0)
            assert result["transport"] == "wifi" and result["model"] and result["system"]
            assert "available" not in result
            assert probe(2**63 - 1)["capacity"] == "low"
            assert not (radio.job / "usb-device.json").exists()
            assert probe(1)["capacity"] == "ok"
            print("PASS Wi-Fi heartbeat, storage privacy, rejected oversized batch before transfer", flush=True)
            radio.cli("wifi", *flags, "--once")
            wait_for(lambda: (docs / (radio.scan["job"] + ".json")).exists(), 30)
            assert radio.check(radio.scan["job"], folder_count=2) == original_assets
            assert radio.report()["reused"] == 2 and radio.report()["transport"] == "wifi"
            assert test.report()["transport"] == "usb"
            assert json.loads((docs / (radio.scan["job"] + ".json")).read_text()) == after
            assert probe(0)["transport"] == "wifi"
            time.sleep(0.6)
            sim("io",udid,"screenshot",radio.root / "wireless.png")
            save_report(radio)
            print("PASS encrypted Wi-Fi loopback transfer, 2 original PhotoKit proofs, no duplicate",flush=True)
            # New album over wireless, followed by a USB resume of this same job.
            sim("terminate", udid, BUNDLE)
            sim("launch", udid, BUNDLE, "--audit", "--test-usb", "--test-wifi", "-shareFreeSpace", "YES")
            def shared():
                try:
                    return probe(0).get("available", 0) > 0
                except subprocess.CalledProcessError:
                    return False
            wait_for(shared, 20)
            before = after
            fresh = radio.root / "C 无线"
            fresh.mkdir()
            for name in ["海边.jpg", "合照.png"]:
                shutil.copyfile(radio.src / name, fresh / name)
            radio.src = fresh
            radio.job = radio.root / "job-c"
            radio.scan = radio.cli("scan", "--source", fresh, "--mode", "simulator")
            assert radio.scan["pendingBytes"] == sum(p.stat().st_size for p in fresh.iterdir())
            radio.cli("wifi", *flags, "--once")
            audit = docs / (radio.scan["job"] + ".json")
            wait_for(audit.exists, 30)
            links = radio.check(radio.scan["job"], folder_count=2)
            after = json.loads(audit.read_text())
            assert after["images"] == before["images"] + 2 and after["collections"] == before["collections"] + 1
            assert radio.report()["transport"] == "wifi" and radio.report()["pendingBytes"] == 0
            assert all(after["members"][album] == members for album, members in before["members"].items())
            assert probe(0)["transport"] == "wifi"
            time.sleep(0.6)
            sim("io", udid, "screenshot", radio.root / "new-wireless.png")
            resume = radio.cli("resume")["id"]
            with Cable(radio, 29843) as cable:
                cable.start(test.test_key, once=True)
                assert radio.server.wait(timeout=40) == 0
                audit = docs / (resume + ".json")
                wait_for(audit.exists, 30)
                assert radio.check(resume, folder_count=2) == links
                assert json.loads(audit.read_text()) == after and radio.report()["transport"] == "usb"
            print("PASS wrong key blocked, storage opt-in, new Wi-Fi album with 2 originals, USB resume unchanged", flush=True)
            from formats import exercise_formats
            exercise_formats(radio, flags, probe(0)["formats"], docs, container)
    finally:
        # This UUID can only come from the successful create above.
        subprocess.run(["xcrun", "simctl", "shutdown", udid], check=False)
        sim("delete", udid)


if __name__ == "__main__":
    main()
