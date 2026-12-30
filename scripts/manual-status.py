"""Read only PhotoBridge Mac task summaries. No key or source access, no device I/O."""
import argparse
import json
import re
import subprocess
from pathlib import Path


def jobs(private):
    groups = [private]
    devices = private / "Devices"
    if devices.is_dir() and not devices.is_symlink():
        groups.extend(p for p in sorted(devices.iterdir()) if re.fullmatch("[0-9a-f]{24}", p.name)
                      and p.is_dir() and not p.is_symlink())
    for group in groups:
        if not group.is_dir() or group.is_symlink():
            continue
        for job in sorted(group.iterdir()):
            if not re.fullmatch("[0-9a-f]{64}", job.name) or job.is_symlink() or not job.is_dir():
                continue
            identity = group.name if group != private else "legacy"
            binding = job / "usb-device.json"
            if binding.is_file() and not binding.is_symlink():
                paired = json.loads(binding.read_text())
                if identity == "legacy":
                    identity = paired
                elif identity != paired:
                    link = group / "usb-link.json"
                    if link.is_symlink() or not link.is_file() or json.loads(link.read_text()) != paired:
                        raise ValueError("unexpected device binding")
            yield identity, job


def summaries(proofs=False):
    private = Path.home() / "Library/Application Support/PhotoBridge/Manual"
    helper = Path(__file__).resolve().parents[1] / ".local/photobridge"
    if not helper.is_file():
        helper = Path.home() / "Applications/PhotoBridge.app/Contents/Helpers/photobridge"
    rows = []
    albums, assets = set(), set()
    verified_bytes = 0
    devices = {}
    for identity, job in jobs(private):
        scope = devices.setdefault(identity, "phone-" + str(len(devices) + 1))
        if not (job / "manifest.json").exists():
            rows.append({"task": job.name[:8], "device": scope, "state": "preparing"})
            continue
        process = subprocess.run([helper, "report" if proofs else "status", "--job", job], capture_output=True, check=True)
        report = json.loads(process.stdout)
        assert report["mode"] == "usb" and len(report["albums"]) == 1
        assert report["verified"] + report["failed"] + report["pending"] == report["total"]
        result = {key: report[key] for key in ("total", "verified", "failed", "pending", "candidateBytes", "reasons")}
        result["task"] = job.name[:8]
        result["device"] = scope
        result["transport"] = report.get("transport")
        result["pendingBytes"] = report.get("pendingBytes")
        command = job / "command.json"
        current = json.loads(command.read_text())["id"] if command.is_file() else report["job"]
        result["passComplete"] = report.get("completedCommand") == current
        if proofs:
            passed = [entry for entry in report.get("items", []) if entry["status"] == "verified"]
            for entry in passed:
                if not (entry["source"] == entry["stage"] == entry["library"]
                        and entry["originalName"] and entry["member"] and entry["album"] == entry["target"]
                        and len(entry["collectionIDs"]) == 1 and entry["asset"]):
                    raise ValueError("inconsistent photo receipt")
                albums.update((identity, cid) for cid in entry["collectionIDs"])
                assets.add((identity, entry["asset"]))
                verified_bytes += entry["source"]["size"]
            if len(passed) != result["verified"]:
                raise ValueError("inconsistent verified count")
            result["proofs"] = len(passed)
            result["reused"] = report.get("reused", 0)
        rows.append(result)
    if proofs:
        return {"jobs": rows, "distinctAlbumsWithPhotos": len(albums), "distinctAssets": len(assets),
                "verifiedBytes": verified_bytes}
    return rows


if __name__ == "__main__":
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--proofs", action="store_true", help="also check receipt evidence without printing IDs or filenames")
    print(json.dumps(summaries(args.parse_args().proofs), ensure_ascii=False, indent=2))
