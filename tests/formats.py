"""Exercise old jobs with mislabeled images on a disposable Photos library."""
import base64
import hashlib
import json
import shutil
import subprocess
from integration import GO, wait_for


def exercise_formats(test, flags, types, docs, container):
    source = test.root / "D 格式"
    source.mkdir()
    input_image = test.src / "合照.png"
    shutil.copyfile(input_image, source / "original.png")
    for kind in ("heic", "gif", "tiff"):
        subprocess.check_call(["sips", "-s", "format", kind, input_image, "--out", source / ("demo." + kind)],
                              stdout=subprocess.DEVNULL)
    (source / "demo.heic").rename(source / "mislabeled.jpg")
    # Solid blue 64x64 lossless synthetic WebP encoded from a generated PPM.
    (source / "blue.png").write_bytes(base64.b64decode("UklGRiQAAABXRUJQVlA4TBcAAAAvP8APAAdQsirUvf8BICH8f69F9D/1AwA="))
    test.job = test.root / "job-formats"
    test.src = source
    scan = test.cli("scan", "--source", source, "--mode", "simulator")
    assert scan["total"] == 5
    manifest = test.job / "manifest.json"
    job = json.loads(manifest.read_text())
    by_name = {i["name"]: i for i in job["manifest"]["items"]}
    print("ImageIO formats", [(k, v.get("type")) for k, v in by_name.items()], flush=True)
    assert by_name["blue.png"]["type"] == "org.webmproject.webp"
    assert by_name["mislabeled.jpg"]["type"] == "public.heic"
    assert all(i["type"] in types for i in by_name.values())
    prior_source = by_name["mislabeled.jpg"]["source"]
    for name, item in by_name.items():
        if name != "original.png":
            item.pop("source")
            item.pop("type")
            job["unsent"].pop(item["id"])
            item["issue"] = "unsupported"
    manifest.write_text(json.dumps(job))

    def transmit(command):
        result = subprocess.run([GO, "wifi", "--job", test.job, *flags, "--once", "--progress"],
                                timeout=65, capture_output=True, text=True)
        assert result.returncode == 0, result.stderr
        pulses = [json.loads(line[3:]) for line in result.stderr.splitlines() if line.startswith("PB ")]
        assert pulses and pulses[-1]["available"] > 0
        if command != scan["job"] and source.name == "D 格式" and len(json.loads((test.job / "command.json").read_text())["only"]) == 1:
            assert all(pulse["speed"] == 0 for pulse in pulses)
            print("PASS legacy staged HEIC recovered with zero transmitted photo bytes", flush=True)
        else:
            assert any(pulse["speed"] > 0 for pulse in pulses)
        audit = docs / (command + ".json")
        wait_for(audit.exists, 30)
        report = test.report()
        print("PhotoKit formats", [(r["path"], r["status"], r.get("reason")) for r in report["items"]], flush=True)
        for r in report["items"]:
            if r["status"] != "verified":
                continue
            b = (source / r["path"]).read_bytes()
            assert r["source"] == r["stage"] == r["library"] == {"size":len(b), "sha256":hashlib.sha256(b).hexdigest()}
            assert r["originalName"] and r["member"] and r["album"] == r["target"]
        return report

    initial = transmit(scan["job"])
    assert initial["verified"] == 1 and initial["failed"] == 4
    receipt = test.job / "receipts" / (by_name["original.png"]["id"] + ".json")
    saved = receipt.read_bytes()
    (source / "new.png").write_bytes(input_image.read_bytes())

    def retry(target, count):
        plan = test.cli("prepare", "--failed", target, "--source", source, "--formats", ",".join(types))
        assert plan["total"] == count
        action = json.loads((test.job / "command.json").read_text())
        assert len(action["only"]) == count and action["action"] == "retry-selected"
        report = transmit(action["id"])
        assert report["total"] == 5 and receipt.read_bytes() == saved
        return report

    # Model an existing 0.8 bad_image journal, including its exact staging bytes.
    old = json.loads(manifest.read_text())
    image = next(i for i in old["manifest"]["items"] if i["name"] == "mislabeled.jpg")
    image.pop("issue")
    image["source"] = prior_source
    manifest.write_text(json.dumps(old))
    state = container / "Library/Application Support" / scan["job"]
    stage = state / (image["id"] + ".jpg")
    shutil.copyfile(source / image["name"], stage)
    failed = {"status":"failed", "reason":"bad_image", "stage":prior_source, "attempt":1,
              "member":False, "originalName":False}
    (state / (image["id"] + ".json")).write_text(json.dumps(
        {"receipt":failed, "acknowledged":True, "readyToPost":True}))
    (test.job / "receipts" / (image["id"] + ".json")).write_text(json.dumps(failed))
    single = retry(image["id"], 1)
    assert not stage.exists() and next(r for r in single["items"] if r["id"] == image["id"])["attempt"] == 2
    assert single["verified"] == 2 and single["failed"] == 3
    batch = retry("all", 3)
    if batch["verified"] == 5:
        assert not batch["pending"] and not batch["failed"]
        summary = container / "Library/Application Support" / scan["job"] / "summary.json"
        assert json.loads(summary.read_text())["verified"] == 5
        print("PASS HEIC/JPEG suffix, WebP/PNG suffix, GIF, TIFF, single and bulk retry preserve successful receipt", flush=True)
    print("DNG advertised", "com.adobe.raw-image" in types, flush=True)
    raw = test.root / "E DNG"
    raw.mkdir()
    (raw / "raw.DNG").write_bytes(synthetic_dng())
    test.job = test.root / "job-dng"
    source = raw
    scan = test.cli("scan", "--source", source, "--mode", "simulator")
    plan = test.cli("prepare", "--formats", ",".join(types))
    if "com.adobe.raw-image" in types:
        assert plan["total"] == 1
        command = json.loads((test.job / "command.json").read_text())
        raw_result = transmit(command["id"])
        assert raw_result["verified"] == 1
        print("PASS DNG original data and filename", flush=True)
    else:
        assert plan["total"] == 0 and test.report()["reasons"] == {"unsupported_format":1}
        print("PASS no DNG transfer when not supported on this device", flush=True)
    assert batch["verified"] == 5


def synthetic_dng():
    """Uncompressed 16-bit RGGB test pattern, no camera data or external files."""
    import struct
    def pack(fmt, *items):
        return struct.pack("<" + fmt, *items)
    w, h = 512, 512
    body = b"".join(pack("H", (x + y + 1) * 48) for y in range(h) for x in range(w))
    tags = {}
    def tag(key, kind, raw):
        tags[key] = (kind, len(raw) // {1:1, 2:1, 3:2, 4:4, 5:8, 10:8}[kind], raw)
    for key, value in [(256,w), (257,h), (273,0), (278,h), (279,len(body)), (50717,65535)]:
        tag(key, 4, pack("I", value))
    for key, value in [(258,16), (259,1), (262,32803), (274,1), (277,1), (284,1), (50778,21)]:
        tag(key, 3, pack("H", value))
    tag(33421, 3, pack("HH", 2, 2))
    tag(33422, 1, bytes([0, 1, 1, 2]))
    tag(50706, 1, bytes([1, 4, 0, 0]))
    tag(50707, 1, bytes([1, 1, 0, 0]))
    tag(50708, 2, b"Synthetic Camera\x00")
    tag(50721, 10, b"".join(pack("ii", int(i%4 == 0), 1) for i in range(9)))
    tag(50728, 5, pack("II", 1, 1)*3)
    def header(offset):
        tag(273, 4, pack("I", offset))
        table = b"II" + pack("HIH", 42, 8, len(tags))
        start = len(table) + 12*len(tags) + 4
        data = b""
        for key, (kind, count, raw) in sorted(tags.items()):
            table += pack("HHI", key, kind, count)
            if len(raw) <= 4:
                table += raw.ljust(4,b"\0")
            else:
                table += pack("I", start + len(data))
                data += raw + (b"\0" if len(raw)%2 else b"")
        return table + pack("I", 0) + data
    return header(len(header(0))) + body
