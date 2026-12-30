"""Use an isolated home and unserved jobs to check the multi-device report."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
helper = root / ".local/photobridge"
with tempfile.TemporaryDirectory(dir=root / ".local") as d:
    home = Path(d)
    base = home / "Library/Application Support/PhotoBridge/Manual"
    src = home / "private-test-album"
    src.mkdir()
    (src / "sample.jpg").write_bytes(b"scan-only")
    for i in range(3):
        group = base if i == 0 else base / "Devices" / ("ab"[i-1] * 24)
        group.mkdir(parents=True)
        job = group / ("f" * 64)
        subprocess.run([helper, "scan", "--mode", "usb", "--job", job, "--source", src],
                       check=True, stdout=subprocess.DEVNULL)
        (job / "usb-device.json").write_text(json.dumps(("b" if i == 2 else "a") * 24))
        (job / "transport.json").write_text(json.dumps("wifi" if i == 2 else "usb"))
    (base / "Devices" / ("c" * 24)).symlink_to(group, target_is_directory=True)
    (base / "Archive" / ("d" * 64)).mkdir(parents=True)
    result = subprocess.check_output(["python3", "-B", root / "scripts/manual-status.py", "--proofs"],
                                     text=True, env=dict(os.environ, HOME=str(home)))
    assert all(secret not in result for secret in [str(home), "private-test-album", "sample.jpg", "b" * 24])
    rows = json.loads(result)["jobs"]
    assert len(rows) == 3 and [r["device"] for r in rows] == ["phone-1", "phone-1", "phone-2"]
    assert [r["transport"] for r in rows] == ["usb", "usb", "wifi"]
    assert all(r["pendingBytes"] == 9 and r["proofs"] == 0 and r["pending"] == 1 for r in rows)
    print("PASS legacy and two-device reports, routes, archive and symlink exclusion, redaction")
