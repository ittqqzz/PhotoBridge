"""Run only in a disposable, newly created iPhone simulator with generated samples."""
import argparse
import hashlib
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


def check_export(test, docs, udid, key):
    fixture = docs / "export-fixture"
    first = fixture / "first" / "sample.jpg"
    second = fixture / "second" / "sample.jpg"
    large = fixture / "first" / "large.png"
    for target, source in [(first, "海边.jpg"), (second, "01相机.jpg"), (large, "合照.png"),
                           (fixture / "unfiled.jpg", "海边.jpg")]:
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(test.root / "samples" / "A 旅行" / source, target)
    pair = test.root / "export.key"
    pair.write_text(key.hex() + "\n")
    pair.chmod(0o600)
    destination = test.root / "export"
    destination.mkdir()
    occupied = destination / "导出测试"
    occupied.mkdir()
    (occupied / "existing.txt").write_text("existing fixture")
    sim("launch", "--terminate-running-process", udid, BUNDLE, "--audit", "--test-usb")
    with Cable(test, 29843, parallel=True) as cable:
        route = ["--test-mux", cable.path, "--device", hashlib.sha256(cable.serial.encode()).hexdigest()[:24],
                 "--key", pair]
        def catalog():
            result = subprocess.run([GO, "export-albums", *route], capture_output=True, timeout=12)
            return json.loads(result.stdout) if result.returncode == 0 else None

        def permission_required():
            result = subprocess.run([GO, "export-albums", *route], capture_output=True, timeout=12)
            return result.returncode != 0 and "允许导出" in result.stderr.decode()

        wait_for(permission_required, 20)
        sim("launch", "--terminate-running-process", udid, BUNDLE, "--test-usb", "--test-export")
        wait_for((fixture / "ready").exists, 40)
        awake = docs / "screen-awake.json"
        wait_for(lambda: awake.exists() and json.loads(awake.read_text()) is True, 10)
        albums = wait_for(catalog, 20)["albums"]
        chosen_titles = {"重名相簿", "跨相簿", "空相簿", "导出队列", "后续相簿"}
        chosen = [a for a in albums if a["title"] in chosen_titles]
        assert {a["title"]: a["count"] for a in chosen} == {
            "重名相簿": 3, "跨相簿": 1, "空相簿": 0, "导出队列": 1, "后续相簿": 1}
        assert all([f["title"] for f in a["folders"]] == ["导出测试", "第二层"] for a in chosen)
        assert any(a["title"] == "不导出" and a["count"] == 1 for a in albums)
        selected = json.dumps([album["id"] for album in chosen])
        def run_export(target, selection=selected):
            proc = subprocess.run([GO, "export", *route, "--out", target], input=selection,
                                  text=True, capture_output=True, check=True, timeout=45)
            return json.loads(proc.stdout)

        unfiled, = [album for album in albums if album.get("unfiled")]
        expected = json.loads((fixture / "ready").read_text())
        selection = json.dumps([unfiled["id"]])
        unfiled_output = test.root / "unfiled-export"
        unfiled_output.mkdir()
        library = run_export(unfiled_output, selection)
        assert library["status"] == "complete" and library["verified"] == unfiled["count"], library
        saved_report = Path(library["report"])
        assert saved_report.is_relative_to(unfiled_output / ".photobridge-export")
        assert not list(unfiled_output.glob("*.json"))
        album, = json.loads(saved_report.read_text())["albums"]
        assets = {asset["id"]: asset for asset in album["assets"]}
        assert album["path"] == "未归入相簿" and album["unfiled"]
        assert set(expected["unfiled"]) == set(assets) and not set(expected["filed"]) & set(assets)
        for asset_id, name in zip(expected["unfiled"], ("unfiled.jpg", "unfiled.mov")):
            resource, = assets[asset_id]["resources"]
            data = (unfiled_output / album["path"] / resource["path"]).read_bytes()
            proof = {"sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}
            assert resource["name"] == name and data == (fixture / name).read_bytes()
            assert resource["source"] == resource["received"] == resource["readback"] == proof
        repeated_library = run_export(unfiled_output, selection)
        assert repeated_library["reused"] == unfiled["count"] and repeated_library["transferredBytes"] == 0
        assert json.loads(awake.read_text()) is True
        print("PASS unfiled photo and video, ordinary album exclusion and three proofs", flush=True)

        cable.cut_download = True
        interrupted = run_export(destination)
        assert interrupted["status"] == "interrupted", interrupted
        assert list(destination.rglob(".photobridge-partial-*"))
        result = run_export(destination)
        assert result["resumedBytes"] >= 256 * 1024 and result["reused"] > 0, result
        connections = cable.connections
        repeated = run_export(destination)
        assert repeated["reused"] == 6 and repeated["transferredBytes"] == 0, repeated
        assert cable.connections == connections + 1 and cable.max_active >= 2

        old = test.root / "old-export"
        shutil.copytree(destination, old, ignore=shutil.ignore_patterns(".photobridge-export", "PhotoBridge 导出报告 *"))
        legacy = json.loads(Path(result["report"]).read_text())
        legacy["version"] = 1
        (old / "PhotoBridge 导出报告 20261230-000000.json").write_text(json.dumps(legacy))
        migrated = run_export(old)
        assert migrated["verified"] == 6 and migrated["transferredBytes"] == 0, migrated
        migrated_again = run_export(old)
        assert migrated_again["reused"] == 6 and migrated_again["transferredBytes"] == 0, migrated_again

    assert (result["status"], result["verified"], result["files"], result["albumsDone"]) == ("complete", 6, 6, 5)
    report = json.loads(Path(result["report"]).read_text())
    assert report["transport"] == "test-mux"
    assert {a["title"]: a["id"] for a in report["albums"]} == {a["title"]: a["id"] for a in chosen}
    nested = destination / "导出测试 (2)" / "第二层"
    assert (occupied / "existing.txt").read_text() == "existing fixture"
    assert (nested / "空相簿").is_dir() and not list((nested / "空相簿").iterdir())
    for album in report["albums"]:
        assert destination / album["path"] == nested / album["title"]
        for asset in album["assets"]:
            for resource in asset["resources"]:
                data = (destination / album["path"] / resource["path"]).read_bytes()
                proof = {"sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}
                assert resource["source"] == resource["received"] == resource["readback"] == proof
    assert {p.read_bytes() for p in (nested / "重名相簿").iterdir()} == {first.read_bytes(), second.read_bytes(), large.read_bytes()}
    assert {p.name for p in (nested / "重名相簿").iterdir()} == {"sample.jpg", "sample (2).jpg", "large.png"}
    assert (nested / "跨相簿" / "sample.jpg").read_bytes() == first.read_bytes()
    assert not list(destination.rglob("不导出"))
    print("PASS PhotoKit USB export unfiled photo and video, album exclusion, three proofs, offset resume, and v1 reuse",
          flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--usb", action="store_true", help="use private usbmuxd test socket")
    parser.add_argument("--export-only", action="store_true", help="run the USB export scenario in the disposable simulator")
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
        if args.export_only:
            test = Run("simulator")
            sim("launch", udid, BUNDLE, "--test-usb")
            key = container / "Library/Application Support/usb.key"
            wait_for(key.exists, 20)
            check_export(test, docs, udid, key.read_bytes())
            return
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
            check_export(radio, docs, udid, test.test_key)
    finally:
        # This UUID can only come from the successful create above.
        subprocess.run(["xcrun", "simctl", "shutdown", udid], check=False)
        sim("delete", udid)


if __name__ == "__main__":
    main()
