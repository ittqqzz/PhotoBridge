"""Only synthetic data. This test never touches Photos, real USB or the desktop."""
import json
import re
from integration import Run


def main():
    test = Run()
    with test:
        test.offline()
    original = test.report()
    original_photos = {p.name: p.read_bytes() for p in test.assets()}
    album = next((test.base / "files").glob("*.album"))
    album_bytes = album.read_bytes()
    original_ids = {e["id"] for e in original["items"] if e["status"] == "simulated"}
    def check_existing():
        assert list((test.base / "files").glob("*.album")) == [album]
        assert album.read_bytes() == album_bytes
        assert all((test.base / "files" / n).read_bytes() == data for n, data in original_photos.items())

    test.cli("refresh")
    assert test.report()["simulated"] == 5
    collision = test.src / "海边.jpg"
    changed = (test.src / "01相机.jpg").read_bytes()
    collision.write_bytes(changed)
    (test.src / "新增.jpg").write_bytes(changed)
    test.cli("refresh")
    assert test.report()["pending"] == 2
    test.cli("resume")
    with test:
        test.offline("name-conflict")
    check_existing()
    assert not collision.exists()
    renamed = list(test.src.glob("海边_*.jpg"))
    assert len(renamed) == 1 and re.fullmatch(r"海边_[A-Z2-9]{6}\.jpg", renamed[0].name)
    assert renamed[0].read_bytes() == changed
    report = test.report()
    assert report["simulated"] == 7 and report["pending"] == 0, report["reasons"]
    assert original_ids <= {e["id"] for e in report["items"] if e["status"] == "simulated"}
    assert any(e["path"] == renamed[0].name and e["originalName"] for e in report["items"])
    test.cli("refresh")
    test.cli("retry")
    with test:
        test.offline()
    assert len(test.assets()) == 7
    check_existing()
    print("PASS unchanged file IDs, safe append, forced name collision, six-character Mac suffix, replay")

    separate = Run()
    with separate:
        separate.offline(base=test.base)
    result = separate.report()
    assert result["reused"] == result["simulated"] == 5 and len(test.assets()) == 7
    check_existing()
    print("PASS new task uses same album and exact existing originals")

    # Emulate a user deleting from a synthetic file store, never a photo library.
    for full in (False, True):
        case = Run()
        with case:
            case.offline()
        old = case.report()
        target = next((case.base / "files").glob("*.album"))
        doomed = case.assets() if full else case.assets()[:1]
        if full:
            target.unlink()
        for asset in doomed:
            asset.with_suffix(".json").unlink()
            asset.unlink()
        remaining = {p.name: p.read_bytes() for p in case.assets()}
        case.cli("refresh")
        case.cli("resume")
        with case:
            case.offline(code=1)
        assert {p.name: p.read_bytes() for p in case.assets()} == remaining
        assert case.report()["simulated"] == 5
        assert not full or not target.exists()
        events = case.base / old["job"] / "events.jsonl"
        assert json.loads(events.read_text().splitlines()[-1])["event"] == "history_changed"
        # Same transition as the Mac reset button. Archive, then scan on next start.
        case.job.rename(case.root / "archived")
        fresh = case.cli("scan", "--source", case.src, "--mode", case.mode)
        assert fresh["job"] != old["job"] and fresh["pending"] == 6
        with case:
            case.offline()
        case.check(fresh["job"])
        assert len(case.assets()) == 5 and len(list(target.parent.glob("*.album"))) == 1
        assert case.report().get("reused", 0) == len(remaining)
        assert all((target.parent / n).read_bytes() == b for n, b in remaining.items())
        print("PASS reset after user deletion:", "whole album" if full else "one image")

    duplicate = album.with_name("ambiguous.album")
    duplicate.write_bytes(album_bytes)
    other = Run()
    with other:
        other.offline(base=test.base, code=1)
    assert len(test.assets()) == 7 and len(list(album.parent.glob("*.album"))) == 2
    print("PASS multiple matching albums with no binding stop without mutation")


if __name__ == "__main__":
    main()
