"""A private usbmuxd stand-in. Never opens /var/run/usbmuxd or a phone."""
import json
import os
import plistlib
import select
import socket
import struct
import subprocess
import threading
import time

from integration import GO, SWIFT, Run, wait_for


def exact(stream, count):
    out = b""
    while len(out) < count:
        part = stream.recv(count - len(out))
        if not part:
            raise EOFError()
        out += part
    return out


class Cable:
    def __init__(self, test, port, parallel=False):
        self.test = test
        self.path = test.root / "usb.test-mux"
        self.port = port
        self.stop = threading.Event()
        self.error = None
        self.cut = False
        self.cut_download = False
        self.parallel = parallel
        self.handlers = []
        self.lock = threading.Lock()
        self.active = 0
        self.max_active = 0
        self.connections = 0
        self.connected = True
        self.device_id = 71
        self.serial = "simulated-device"
        self.listener = socket.socket(socket.AF_UNIX)
        self.listener.bind(str(self.path))
        self.listener.listen(8 if parallel else 2)
        self.listener.settimeout(0.25)
        self.thread = threading.Thread(target=self.serve, daemon=True)

    def serve(self):
        while not self.stop.is_set():
            try:
                stream, _ = self.listener.accept()
                if self.parallel:
                    handler = threading.Thread(target=self.handle, args=(stream,), daemon=True)
                    self.handlers.append(handler)
                    handler.start()
                else:
                    self.handle(stream)
            except (socket.timeout, EOFError, ConnectionError):
                pass
            except Exception as error:
                self.error = error
                return

    def handle(self, stream):
        try:
            with stream:
                self.call(stream)
        except (socket.timeout, EOFError, ConnectionError):
            pass
        except Exception as error:
            self.error = error

    def call(self, stream):
        stream.settimeout(5)
        length, version, kind, tag = struct.unpack("<IIII", exact(stream, 16))
        assert (version, kind) == (1, 8) and 16 < length < 4096
        query = plistlib.loads(exact(stream, length - 16))
        def reply(value):
            payload = plistlib.dumps(value)
            header = struct.pack("<IIII", len(payload) + 16, 1, 8, tag)
            stream.sendall(header[:5])
            stream.sendall(header[5:] + payload)

        if query["MessageType"] == "ListDevices":
            devices = [{"DeviceID": 44, "Properties": {"ConnectionType": "Network",
                                                        "SerialNumber": self.serial}}]
            if self.connected:
                entry = {"MessageType": "Attached", "Properties": {
                    "DeviceID": self.device_id, "ConnectionType": "USB", "SerialNumber": self.serial}}
                if self.device_id == 71:
                    entry["DeviceID"] = self.device_id
                devices.append(entry)
            reply({"DeviceList": devices})
            return
        assert query["MessageType"] == "Connect"
        assert query["DeviceID"] == self.device_id and self.connected
        assert query["PortNumber"] == socket.htons(29843)
        try:
            app = socket.create_connection(("127.0.0.1", self.port), timeout=2)
        except OSError:
            reply({"MessageType": "Result", "Number": 3})
            return
        with self.lock:
            self.active += 1
            self.max_active = max(self.max_active, self.active)
        try:
            with app:
                self.forward(stream, app, reply)
        finally:
            with self.lock:
                self.active -= 1

    def forward(self, stream, app, reply):
        reply({"MessageType": "Result", "Number": 0})
        self.connections += 1
        total = 0
        downloaded = 0
        app.settimeout(30)
        stream.settimeout(30)
        while not self.stop.is_set():
            readable, _, _ = select.select([stream, app], [], [], 0.2)
            for source in readable:
                chunk = source.recv(65536)
                if not chunk:
                    return
                if source is stream:
                    total += len(chunk)
                    if self.cut and total >= 360000:
                        app.sendall(chunk[:len(chunk) - (total - 360000)])
                        self.cut = False
                        self.connected = False
                        return
                else:
                    downloaded += len(chunk)
                    with self.lock:
                        cut_now = self.cut_download and downloaded >= 500000
                        if cut_now:
                            self.cut_download = False
                    if cut_now:
                        stream.sendall(chunk[:len(chunk) - (downloaded - 500000)])
                        return
                dest = app if source is stream else stream
                dest.sendall(chunk)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.test.stop()
        self.stop.set()
        self.thread.join(5)
        for handler in self.handlers:
            handler.join(5)
        self.listener.close()
        self.path.unlink(missing_ok=True)
        if self.error:
            raise self.error

    def start(self, key, once=False):
        path = self.test.root / ("pair-%s.key" % time.monotonic_ns())
        # Provision this synthetic key only in the offline harness. The
        # shipping pair command accepts a short code over a real USB session.
        with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as secret:
            secret.write(key.hex() + "\n")
        assert path.stat().st_mode & 0o777 == 0o600
        cmd = [GO, "usb", "--job", self.test.job, "--key", path, "--test-mux", self.path]
        if once:
            cmd.append("--once")
        self.test.server = subprocess.Popen(cmd, stdout=subprocess.PIPE)

    def receive(self, key, success=True):
        secret = self.test.root / "offline.key"
        secret.write_bytes(key)
        proc = subprocess.run([SWIFT, self.test.base, secret, "none", str(self.port)], timeout=40)
        assert proc.returncode == (0 if success else 1), proc.returncode


def main():
    test = Run()
    assert (test.src / "合照.png").stat().st_size > 256 * 1024
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    secret = os.urandom(16)
    with Cable(test, port) as usb:
        usb.start(os.urandom(16))
        usb.receive(secret, False)
        assert test.server.wait(timeout=10) != 0
        assert not (test.job / "usb-device.json").exists() and not test.assets()
        print("PASS wrong pairing key rejected before transfer")
        usb.cut = True
        usb.start(secret)
        usb.receive(secret, False)
        assert not usb.connected
        partials = list(test.base.rglob("*.partial"))
        assert len(partials) == 1 and 0 < partials[0].stat().st_size < (test.src / "合照.png").stat().st_size
        checkpoint = partials[0].stat().st_size
        assert (test.job / "usb-device.json").exists()
        usb.device_id = 105
        usb.connected = True
        usb.receive(secret)
        assets = test.check(test.scan["job"])
        assert not list(test.base.rglob("*.partial"))
        for path in [test.job / "events.jsonl", test.base / test.scan["job"] / "events.jsonl"]:
            data = path.read_text()
            events = [json.loads(row) for row in data.splitlines()]
            assert any(x["event"] == "resume_bytes" and x["bytes"] == checkpoint for x in events)
            assert secret.hex() not in data and "合照" not in data and "海边" not in data
        print("PASS resumed at",checkpoint,"bytes, logs and original digests checked")
        assert len(test.assets()) == 5
        test.stop()
        command = test.cli("retry")["id"]
        usb.start(secret, once=True)
        usb.receive(secret)
        assert test.server.wait(timeout=10) == 0
        assert test.check(command, 2) == assets and len(test.assets()) == 5
        print("PASS USB test socket, mid-file disconnect, new USB device ID, restart, retry and --once")
        # A stale album must not look like a successful --once or trigger
        # an endless connection retry. The controller handles exit 12.
        next((test.base / "files").glob("*.album")).unlink()
        test.cli("resume")
        usb.start(secret, once=True)
        usb.receive(secret, False)
        rc = test.server.wait(timeout=10)
        assert rc == 12, rc
        assert test.report()["completedCommand"] == command
        assert len(test.assets()) == 5
        print("PASS USB stale binding reports exit 12, previous evidence untouched")


if __name__ == "__main__":
    main()
