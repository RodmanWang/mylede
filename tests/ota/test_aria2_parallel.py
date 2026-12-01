#!/usr/bin/env python3
"""Exercise aria2's real HTTP Range worker concurrency against a local fixture."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import hashlib
import subprocess
import tempfile
import threading
import time

SIZE = 16 * 1024 * 1024
DATA = bytes(range(256)) * (SIZE // 256)
ACTIVE = 0
MAX_ACTIVE = 0
LOCK = threading.Lock()


class RangeHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def do_HEAD(self):
        self.send_response(200)
        self.send_header("Content-Length", str(SIZE))
        self.send_header("Accept-Ranges", "bytes")
        self.end_headers()

    def do_GET(self):
        global ACTIVE, MAX_ACTIVE
        value = self.headers.get("Range", "")
        if value.startswith("bytes="):
            first, last = value[6:].split("-", 1)
            start = int(first or 0)
            end = min(int(last) if last else SIZE - 1, SIZE - 1)
            code = 206
        else:
            start, end, code = 0, SIZE - 1, 200

        if start >= SIZE or end < start:
            self.send_error(416)
            return

        with LOCK:
            ACTIVE += 1
            MAX_ACTIVE = max(MAX_ACTIVE, ACTIVE)
        try:
            self.send_response(code)
            self.send_header("Content-Length", str(end - start + 1))
            self.send_header("Accept-Ranges", "bytes")
            if code == 206:
                self.send_header("Content-Range", f"bytes {start}-{end}/{SIZE}")
            self.end_headers()
            offset = start
            while offset <= end:
                chunk = DATA[offset:min(offset + 32768, end + 1)]
                self.wfile.write(chunk)
                self.wfile.flush()
                offset += len(chunk)
                time.sleep(0.01)
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            with LOCK:
                ACTIVE -= 1


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), RangeHandler)
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    url = f"http://127.0.0.1:{server.server_port}/firmware.bin"

    try:
        with tempfile.TemporaryDirectory(prefix="myupdate-aria2-") as directory:
            output = Path(directory) / "firmware.bin"
            command = [
                "aria2c", "--dir", directory, "--out", output.name,
                "--split=8", "--max-connection-per-server=8", "--min-split-size=1M",
                "--max-tries=2", "--retry-wait=1", "--connect-timeout=5", "--timeout=10",
                "--file-allocation=none", "--allow-overwrite=true", "--auto-file-renaming=false",
                "--check-certificate=true", "--summary-interval=1", "--console-log-level=error",
                url,
            ]
            result = subprocess.run(command, capture_output=True, text=True, timeout=90)
            if result.returncode:
                raise AssertionError(f"aria2c failed: {result.stderr}\n{result.stdout}")
            actual = output.read_bytes()
            if len(actual) != SIZE or hashlib.sha256(actual).digest() != hashlib.sha256(DATA).digest():
                raise AssertionError("aria2 output did not match the complete source image")
            if MAX_ACTIVE < 4:
                raise AssertionError(f"aria2 did not use parallel Range requests (peak={MAX_ACTIVE})")
            if MAX_ACTIVE > 8:
                raise AssertionError(f"aria2 exceeded the configured eight-connection limit (peak={MAX_ACTIVE})")
            print(f"aria2 real Range integration passed: peak concurrent requests={MAX_ACTIVE}, size={SIZE}")
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
