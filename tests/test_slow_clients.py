"""A slow or stalled client can't keep other requests from the partner service (#109)."""

from contextlib import closing
from http.client import HTTPConnection
import json
from pathlib import Path
import select
import socket
import tempfile
from threading import Lock, Thread
import time
import unittest

from clearpath.partners import Pairing, PairingServer


class SlowClientTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name)

    def start(self, **settings):
        server_class = type("TestServer", (PairingServer,), settings)
        self.server = server_class(0, Pairing(self.state))
        thread = Thread(target=self.server.serve_forever, daemon=True)
        thread.start()

        def stop():
            self.server.shutdown()
            self.server.server_close()
            thread.join()
        # Cleanups run last first: sockets a test opens close before the server stops.
        self.addCleanup(stop)

    def headers(self, path="/check-in", length=None):
        lines = [f"POST {path} HTTP/1.1", f"Host: 127.0.0.1:{self.server.server_port}",
                 "Authorization: Bearer " + (self.state / "owner-key").read_text(),
                 "Content-Type: application/json"]
        if length is not None:
            lines.append(f"Content-Length: {length}")
        return ("\r\n".join(lines) + "\r\n\r\n").encode()

    def connect(self):
        connection = socket.create_connection(("127.0.0.1", self.server.server_port), timeout=5)
        self.addCleanup(connection.close)
        return connection

    def request(self, method, path, payload=None, timeout=2):
        headers = {"Authorization": "Bearer " + (self.state / "owner-key").read_text()}
        if payload is not None:
            headers["Content-Type"] = "application/json"
            payload = json.dumps(payload)
        with closing(HTTPConnection("127.0.0.1", self.server.server_port, timeout=timeout)) as connection:
            connection.request(method, path, payload, headers)
            response = connection.getresponse()
            return response.status, response.read()

    def revision(self):
        status, data = self.request("GET", "/check-in")
        self.assertEqual(status, 200)
        return json.loads(data)["revision"]

    def check_in(self):
        """A complete check-in, timed. Each step has two seconds before the client gives up."""
        started = time.monotonic()
        status, _ = self.request("POST", "/check-in", {"revision": self.revision(), "complete": True})
        self.assertEqual(status, 204)
        return time.monotonic() - started

    def assert_closed_unanswered(self, connection, within):
        started = time.monotonic()
        connection.settimeout(within)
        try:
            self.assertEqual(connection.recv(1024), b"")
        except ConnectionResetError:
            pass
        return time.monotonic() - started

    def test_stalled_clients_do_not_block_a_check_in(self):
        # The default deadline, which is longer than the check-in is allowed to take.
        self.start()
        stalled = []
        # Connected with nothing sent, stopped partway through the headers, and stopped
        # partway through a body whose length is declared.
        for data in (b"", self.headers()[:40], self.headers(length=60), self.headers(length=60) + b'{"rev',
                     self.headers(path="/requests/site-removal", length=2048) + b"{"):
            connection = self.connect()
            connection.sendall(data)
            stalled.append(connection)
        time.sleep(0.2)
        for _ in range(3):
            self.assertLess(self.check_in(), 1)
        # The stalled connections are still open and unanswered.
        for connection in stalled:
            self.assertEqual(select.select([connection], [], [], 0)[0], [])
        self.assertGreaterEqual(PairingServer.request_deadline, 5)

    def test_a_trickled_request_is_cut_off_at_the_deadline(self):
        self.start(request_deadline=1)
        revision = self.revision()
        body = json.dumps({"revision": revision, "complete": True}).encode()
        for name, data in (("headers", self.headers(length=len(body)) + body),
                           ("body", self.headers(length=len(body)) + body)):
            with self.subTest(name):
                connection = self.connect()
                if name == "body":
                    split = len(data) - len(body)
                    connection.sendall(data[:split])
                    data = data[split:]
                started = time.monotonic()
                closed = None
                # One byte every 0.1 seconds would take several seconds to finish.
                for index in range(len(data) - 1):
                    if select.select([connection], [], [], 0.1)[0]:
                        closed = self.assert_closed_unanswered(connection, 1) + time.monotonic() - started
                        break
                    try:
                        connection.send(data[index:index + 1])
                    except (BrokenPipeError, ConnectionResetError):
                        closed = time.monotonic() - started
                        break
                self.assertIsNotNone(closed, "The trickled request was never cut off.")
                self.assertGreater(closed, 0.8)
                self.assertLess(closed, 2.5)
                # Nothing applied: the check-in revision is the one the trickled request carried.
                self.assertEqual(self.revision(), revision)

    def test_connections_past_the_limit_are_refused_and_slots_come_back(self):
        self.start(connections=3, request_deadline=1)
        stalled = [self.connect() for _ in range(3)]
        time.sleep(0.2)
        # Every slot is held: one more connection is closed at once, unanswered.
        self.assertLess(self.assert_closed_unanswered(self.connect(), 1), 0.5)
        # The deadline frees the slots, and requests are served again.
        for connection in stalled:
            self.assertLess(self.assert_closed_unanswered(connection, 2), 1.5)
        time.sleep(0.1)
        self.assertLess(self.check_in(), 1)

    def test_request_work_runs_one_at_a_time(self):
        self.start()
        check_ins = self.server.pairing.check_ins
        revision = check_ins.revision
        lock = Lock()
        active = []
        overlaps = []

        def slow_revision():
            with lock:
                active.append(None)
                overlaps.append(len(active))
            time.sleep(0.1)
            with lock:
                active.pop()
            return revision()

        check_ins.revision = slow_revision
        results = []
        threads = [Thread(target=lambda: results.append(self.request("GET", "/check-in", timeout=5)[0]))
                   for _ in range(4)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(results, [200] * 4)
        self.assertEqual(max(overlaps), 1)


if __name__ == "__main__":
    unittest.main()
