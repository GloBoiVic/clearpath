"""A slow or stalled client can't keep other requests from the partner service (#109)."""

from contextlib import closing
from http.client import HTTPConnection
import json
from pathlib import Path
import select
import socket
import subprocess
import sys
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

    def headers(self, path="/check-in", length=None, owner=True):
        lines = [f"POST {path} HTTP/1.1", f"Host: 127.0.0.1:{self.server.server_port}",
                 "Content-Type: application/json"]
        if owner:
            lines.append("Authorization: Bearer " + (self.state / "owner-key").read_text())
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

    def check_in_soon(self, within):
        """A check-in once refusals stop, for after slots have just been freed."""
        started = time.monotonic()
        while True:
            try:
                return self.check_in()
            except (ConnectionError, OSError):
                if time.monotonic() - started > within:
                    raise
                time.sleep(0.05)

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
                        self.assert_closed_unanswered(connection, 1)
                        closed = time.monotonic() - started
                        break
                    try:
                        connection.send(data[index:index + 1])
                    except OSError:
                        # The server closed the connection while this byte was on its way.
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
        self.check_in_soon(1)

    def test_slow_bodies_without_the_owner_key_cannot_keep_out_the_owner(self):
        self.start(connections=8, anonymous_body_slots=3)
        stalled = []
        for _ in range(3):
            connection = self.connect()
            connection.sendall(self.headers(path="/decision/confirm", length=200, owner=False) + b"t")
            stalled.append(connection)
        time.sleep(0.2)
        # One more body without the key is refused at once, and its connection freed.
        connection = self.connect()
        connection.sendall(self.headers(path="/decision/confirm", length=200, owner=False))
        connection.settimeout(1)
        self.assertTrue(connection.recv(1024).startswith(b"HTTP/1.0 503 "))
        # The owner's requests still have room.
        for _ in range(3):
            self.assertLess(self.check_in(), 1)
        for connection in stalled:
            self.assertEqual(select.select([connection], [], [], 0)[0], [])

    def test_a_body_shorter_than_declared_is_closed_unanswered(self):
        self.start()
        revision = self.revision()
        body = json.dumps({"revision": revision, "complete": True}).encode()
        connection = self.connect()
        connection.sendall(self.headers(length=len(body) + 5) + body)
        connection.shutdown(socket.SHUT_WR)
        self.assertLess(self.assert_closed_unanswered(connection, 2), 1)
        self.assertEqual(self.revision(), revision)

    def test_the_idle_pass_waits_for_request_work(self):
        self.start()
        passes = []
        self.server.advance = lambda: passes.append(None)
        with self.server.lock:
            self.server.advance_at = 0
            time.sleep(0.8)
            self.assertEqual(passes, [])
        deadline = time.monotonic() + 2
        while not passes and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertEqual(len(passes), 1)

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


class StartupTests(unittest.TestCase):
    def test_a_port_in_use_gives_the_usual_message(self):
        with tempfile.TemporaryDirectory() as directory, \
                closing(socket.socket()) as holder:
            holder.bind(("127.0.0.1", 0))
            holder.listen()
            result = subprocess.run(
                [sys.executable, "-m", "clearpath.partners", "--state-dir", directory,
                 "--port", str(holder.getsockname()[1])],
                capture_output=True, text=True, timeout=20,
            )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr, "Could not start the pairing service.\n")


if __name__ == "__main__":
    unittest.main()
