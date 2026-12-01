"""Tests of the data builders' download (Scripts/_build_common.py), against a local server.

    python3 -I -m unittest discover -s Scripts/tests -p 'test_build_common.py'
"""
import hashlib
import http.server
import importlib.util
import os
import sys
import tempfile
import threading
import unittest

sys.dont_write_bytecode = True
SCRIPTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("_build_common", os.path.join(SCRIPTS, "_build_common.py"))
common = importlib.util.module_from_spec(spec)
spec.loader.exec_module(common)

BODY = bytes(range(256)) * 64


class CutHandler(http.server.BaseHTTPRequestHandler):
    """The first answer stops half way through its Content-Length; a Range request gets the rest."""
    requests = []

    def do_GET(self):
        CutHandler.requests.append(self.headers.get("Range"))
        start = int(self.headers["Range"][6:-1]) if self.headers.get("Range") else 0
        if start:
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{len(BODY) - 1}/{len(BODY)}")
            self.send_header("Content-Length", str(len(BODY) - start))
            self.end_headers()
            self.wfile.write(BODY[start:])
        else:
            self.send_response(200)
            self.send_header("Content-Length", str(len(BODY)))
            self.end_headers()
            self.wfile.write(BODY[:len(BODY) // 2])
        self.close_connection = True

    def log_message(self, *args):
        pass


class DownloadTests(unittest.TestCase):
    def test_a_cut_transfer_is_resumed(self):
        server = http.server.HTTPServer(("127.0.0.1", 0), CutHandler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        saved = common.time.sleep
        common.time.sleep = lambda s: None
        try:
            with tempfile.TemporaryDirectory() as folder:
                path = os.path.join(folder, "file.bin")
                url = f"http://127.0.0.1:{server.server_address[1]}/file.bin"
                ok = common.download(url, path, hashlib.sha256(BODY).hexdigest(), "test")
                self.assertTrue(ok)
                with open(path, "rb") as f:
                    self.assertEqual(f.read(), BODY)
        finally:
            common.time.sleep = saved
            server.shutdown()
            server.server_close()
        self.assertEqual(CutHandler.requests, [None, f"bytes={len(BODY) // 2}-"])


if __name__ == "__main__":
    unittest.main()
