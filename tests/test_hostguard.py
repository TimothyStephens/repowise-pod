"""pod/hostguard.py: only requests a browser sends to the dashboard on loopback reach it.

Run: python3 -I tests/test_hostguard.py (stdlib only; binds 127.0.0.1 on free ports).
"""
import http.client
import http.server
import os
import socket
import subprocess
import sys
import threading
import time
import unittest

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GUARD = os.path.join(HERE, "pod", "hostguard.py")


class Echo(http.server.BaseHTTPRequestHandler):
    """Upstream stand-in: answers 200 with the request headers it received."""
    def do_GET(self):
        body = str(self.headers).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_POST = do_PATCH = do_GET

    def log_message(self, *a):
        pass


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class HostGuard(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Echo)
        threading.Thread(target=cls.upstream.serve_forever, daemon=True).start()
        cls.port = free_port()
        cls.proc = subprocess.Popen([sys.executable, "-I", GUARD, "--listen", f"127.0.0.1:{cls.port}",
                                     "--upstream", f"127.0.0.1:{cls.upstream.server_port}"])
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", cls.port), timeout=0.2).close()
                break
            except OSError:
                time.sleep(0.05)

    @classmethod
    def tearDownClass(cls):
        cls.proc.terminate()
        cls.proc.wait(5)
        cls.upstream.shutdown()

    def request(self, headers, method="GET"):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        c.putrequest(method, "/api/repos", skip_host=True, skip_accept_encoding=True)
        for k, v in headers.items():
            c.putheader(k, v)
        c.endheaders()
        r = c.getresponse()
        return r.status, r.read().decode()

    def test_loopback_host_is_forwarded(self):
        for host in (f"127.0.0.1:{self.port}", f"localhost:{self.port}", "localhost", f"[::1]:{self.port}"):
            status, body = self.request({"Host": host})
            self.assertEqual(status, 200, host)

    def test_same_origin_request_is_forwarded(self):
        status, _ = self.request({"Host": "127.0.0.1:3737", "Origin": "http://127.0.0.1:3737"}, "PATCH")
        self.assertEqual(status, 200)

    def test_each_request_gets_its_own_connection_upstream(self):
        status, body = self.request({"Host": "localhost:3737", "Connection": "keep-alive", "Keep-Alive": "5"})
        self.assertEqual(status, 200)
        self.assertIn("Connection: close", body)
        self.assertNotIn("keep-alive", body.lower().replace("connection: close", ""))

    def test_a_rebound_host_is_refused(self):
        """DNS rebinding: a hostile name that resolves to 127.0.0.1 carries its own Host."""
        status, _ = self.request({"Host": "rebind.evil.example:3737"})
        self.assertEqual(status, 403)

    def test_a_missing_host_is_refused(self):
        status, _ = self.request({})
        self.assertEqual(status, 403)

    def test_a_cross_origin_request_is_refused(self):
        """A page on another site that sends a request to http://127.0.0.1:3737 carries its Origin."""
        for origin in ("https://evil.example", "null", "http://127.0.0.1.evil.example:3737"):
            status, _ = self.request({"Host": "127.0.0.1:3737", "Origin": origin}, "PATCH")
            self.assertEqual(status, 403, origin)

    def test_an_oversized_head_is_refused(self):
        status, _ = self.request({"Host": "localhost", "X-Pad": "a" * 70000})
        self.assertEqual(status, 431)


if __name__ == "__main__":
    unittest.main()
