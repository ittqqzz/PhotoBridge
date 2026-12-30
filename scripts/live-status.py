"""Follow active tasks without opening source files, photos, or pairing keys."""
import argparse
import importlib.util
import json
from pathlib import Path
import time

spec = importlib.util.spec_from_file_location('status', Path(__file__).with_name("manual-status.py"))
status = importlib.util.module_from_spec(spec)
spec.loader.exec_module(status)


def follow(seconds, interval):
    limit = time.monotonic() + seconds
    previous = None
    while True:
        try:
            value = status.summaries()
        except (OSError, ValueError, status.subprocess.CalledProcessError):
            value = {"state": "waiting_for_consistent_snapshot"}
        if value != previous:
            print(time.strftime("%H:%M:%S"), json.dumps(value, ensure_ascii=False), flush=True)
            previous = value
        remaining = limit - time.monotonic()
        if remaining <= 0:
            return
        time.sleep(min(interval, remaining))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=int, default=180)
    parser.add_argument("--interval", type=int, default=3)
    args = parser.parse_args()
    if args.seconds < 0 or args.interval < 1:
        parser.error('invalid duration or interval')
    follow(args.seconds, args.interval)
