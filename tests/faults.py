"""One-shot faults on loopback only, between the synthetic sender and receiver."""
from contextlib import contextmanager
import http.client
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from threading import Thread


@contextmanager
def faulty_link(test, fault):
    pairing = json.loads(test.pair.read_text())
    port = pairing["port"]

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def forward(self):
            upstream = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
            try:
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                headers = {k: self.headers[k] for k in ("Authorization", "X-Command", "X-Receiver",
                                                        "Content-Type", "If-Match") if k in self.headers}
                upstream.request(self.command, self.path, body=body, headers=headers)
                response = upstream.getresponse()
                payload = response.read()
                status = response.status
                if not self.server.injected:
                    if fault == "stage" and self.path.startswith("/v1/files/") and status == 200:
                        payload = bytes([payload[0] ^ 1]) + payload[1:]
                        self.server.injected = True
                    if fault == "lost_reply" and self.path.startswith("/v1/receipts/") and status == 204:
                        # The upstream service has committed, but the client sees an error.
                        status = 503
                        self.server.injected = True
                self.send_response(status)
                for key in ("ETag", "Content-Type"):
                    if response.getheader(key):
                        self.send_header(key, response.getheader(key))
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
            finally:
                upstream.close()

        do_GET = do_POST = forward

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        server.injected = False
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        original = test.pair
        test.pair = test.root / "proxy.json"
        pairing["port"] = server.server_port
        test.pair.write_text(json.dumps(pairing))
        try:
            yield
            assert server.injected
        finally:
            test.pair.unlink()
            test.pair = original
            server.shutdown()
            thread.join()
