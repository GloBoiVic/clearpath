"""Keeping partners' answers refused can't run out a decision window (#113)."""

import email
from http.client import HTTPConnection
import json
from pathlib import Path
import socket
import sqlite3
import tempfile
from threading import Thread
import time
import unittest
from unittest.mock import patch
from urllib.parse import urlencode, urlsplit
from uuid import uuid4

from clearpath.decisions import ALIVE, COPY, GAP, LIFETIME, QUIET
from clearpath.partners import Pairing, PairingServer
from fixtures.mail_sink import accept_all
from fixtures.partner_mail import plain

DAY = 24 * 60 * 60


class RefusalHolds(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name)
        self.now = 2_000_000_000

    def start(self, **settings):
        settings.setdefault("connections", 8)
        settings.setdefault("anonymous_body_slots", 2)
        server_class = type("TestServer", (PairingServer,), settings)
        server = self.server = server_class(0, Pairing(self.state, clock=lambda: self.now))
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        stopped = []

        def stop():
            """A clean shutdown, once."""
            if not stopped:
                stopped.append(True)
                server.shutdown()
                server.server_close()
                thread.join()
        self.stop = stop
        # Cleanups run last first: sockets a test opens close before the server stops.
        self.addCleanup(stop)

    def kill(self):
        """Stops the service loop as a crash or a killed process would: nothing more is recorded."""
        self.server.pairing.decisions.hold.alive = lambda **_: None
        self.server.pairing.decisions.hold.settle = lambda: None
        self.server.shutdown()

    def request(self, method, path, body=None, *, owner=False, form=False):
        headers = {}
        if owner:
            headers["Authorization"] = "Bearer " + (self.state / "owner-key").read_text()
        if body is not None:
            headers["Content-Type"] = "application/x-www-form-urlencoded" if form else "application/json"
            body = urlencode(body) if form else json.dumps(body)
        connection = HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
        try:
            connection.request(method, path, body, headers)
            result = connection.getresponse()
            return result.status, result.read().decode()
        finally:
            connection.close()

    def link(self, path):
        message = email.message_from_bytes(path.read_bytes())
        return urlsplit(plain(message).strip().splitlines()[-1])

    def partners(self):
        for role in ("primary", "backup"):
            self.assertEqual(self.request("POST", "/partners/" + role, {
                "email": role + "@example.test", "revision": 0,
            }, owner=True)[0], 201)
        for path in self.state.joinpath("mail").glob("*.eml"):
            link = self.link(path)
            self.assertEqual(self.request("POST", link.path, {"token": link.fragment}, form=True)[0], 200)

    def status(self, request_id):
        status, body = self.request("POST", "/requests/site-removal",
                                    {"id": request_id, "domain": "blocked.example"}, owner=True)
        self.assertEqual(status, 200)
        return json.loads(body)["outcome"]

    def open_request(self):
        """A removal request whose seven days have started, and its partners' tokens."""
        self.partners()
        request_id = str(uuid4())
        self.assertEqual(self.status(request_id), "pending")
        accept_all(self.server.pairing)
        tokens = {path.stem: self.link(path).fragment for path in (self.state / "mail" / request_id).glob("*.eml")}
        return request_id, tokens

    def vote(self, token, choice):
        return self.request("POST", "/decision/confirm", {"token": token, "choice": choice}, form=True)[0]

    def wait_for(self, condition):
        deadline = time.monotonic() + 3
        while not condition():
            self.assertLess(time.monotonic(), deadline, "The server never got there.")
            time.sleep(0.02)

    def slow_bodies(self):
        """Fill every slot for bodies sent without the owner key, as someone stalling partners would."""
        held = []
        for _ in range(self.server.anonymous_body_slots):
            connection = socket.create_connection(("127.0.0.1", self.server.server_port), timeout=5)
            self.addCleanup(connection.close)
            connection.sendall(self.headers("/decision/confirm", 200) + b"t")
            held.append(connection)
        self.wait_for(lambda: self.server.anonymous_bodies.taken == len(held))
        return held

    def release(self, held):
        for connection in held:
            connection.close()
        self.wait_for(lambda: self.server.anonymous_bodies.taken == 0)

    def headers(self, path, length):
        return (f"POST {path} HTTP/1.1\r\nHost: 127.0.0.1:{self.server.server_port}\r\n"
                f"Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {length}\r\n\r\n").encode()

    def assert_refused(self, path="/decision/confirm"):
        """A partner's answer arriving now gets the busy page, its body unread."""
        with socket.create_connection(("127.0.0.1", self.server.server_port), timeout=5) as connection:
            connection.sendall(self.headers(path, 100))
            connection.settimeout(2)
            answer = b""
            while chunk := connection.recv(4096):
                answer += chunk
        self.assertTrue(answer.startswith(b"HTTP/1.0 503 "), answer[:40])
        self.assertIn(b"Open the link in your email again in a few minutes.", answer)

    def test_a_window_does_not_run_out_while_partners_are_refused_and_a_later_deny_counts(self):
        self.start()
        request_id, tokens = self.open_request()
        self.now += LIFETIME - DAY
        held = self.slow_bodies()
        self.assert_refused()
        self.assert_refused("/decision/preview")
        # Two days of refusals carry the request past its original deadline. The owner's requests
        # still get through, and nothing times out.
        self.now += 2 * DAY
        self.assertEqual(self.status(request_id), "pending")
        self.release(held)
        # The hold lasts QUIET seconds more, then the window has the day it had left.
        self.now += QUIET + DAY - 1
        self.assertEqual(self.status(request_id), "pending")
        self.assertEqual(self.vote(tokens["backup"], "deny"), 200)
        self.assertEqual(self.status(request_id), "denied")

    def test_without_an_answer_the_window_runs_out_only_after_the_held_time(self):
        self.start()
        request_id, _ = self.open_request()
        self.now += LIFETIME - DAY
        held = self.slow_bodies()
        self.now += 3 * DAY
        self.release(held)
        self.now += QUIET + DAY - 1
        self.assertEqual(self.status(request_id), "pending")
        self.now += 1
        self.assertEqual(self.status(request_id), "timed_out")

    def test_gaps_shorter_than_the_quiet_time_do_not_end_a_hold(self):
        self.start()
        clock = self.server.pairing.decisions.clock
        held = self.slow_bodies()
        frozen = clock()
        self.now += DAY
        self.release(held)
        # Reopened within QUIET seconds: still one hold.
        self.now += QUIET - 1
        held = self.slow_bodies()
        self.now += DAY
        self.release(held)
        self.now += QUIET
        self.assertEqual(clock(), frozen)
        self.now += 5
        self.assertEqual(clock(), frozen + 5)
        # A gap longer than QUIET is counted, and a new hold begins after it.
        self.now += QUIET
        self.assertEqual(clock(), frozen + 5 + QUIET)
        held = self.slow_bodies()
        self.now += DAY
        self.assertEqual(clock(), frozen + 5 + QUIET)
        self.release(held)

    def test_a_full_connection_limit_holds_windows_too(self):
        self.start(connections=3)
        clock = self.server.pairing.decisions.clock
        before = clock()
        stalled = [socket.create_connection(("127.0.0.1", self.server.server_port), timeout=5) for _ in range(3)]
        for connection in stalled:
            self.addCleanup(connection.close)
        self.wait_for(lambda: self.server.slots.taken == 3)
        self.now += 2 * DAY
        self.assertEqual(clock(), before)
        for connection in stalled:
            connection.close()
        self.wait_for(lambda: self.server.slots.taken == 0)
        self.now += QUIET + 10
        self.assertEqual(clock(), before + 10)

    def test_a_hold_open_when_the_service_stops_lasts_through_the_restart(self):
        self.start()
        request_id, _ = self.open_request()
        self.now += LIFETIME - DAY
        held = self.slow_bodies()
        frozen = self.server.pairing.decisions.clock()
        # The service's loop writes the hold within moments.
        database = self.state / "pairing.sqlite3"

        def saved():
            with sqlite3.connect(database) as db:
                return db.execute("SELECT held, since FROM window_hold").fetchone()
        self.wait_for(lambda: saved() == (0, self.now))
        # The service stops without ending the hold, and starts again three days later.
        self.now += 3 * DAY
        restarted = Pairing(self.state, clock=lambda: self.now)
        self.assertEqual(restarted.decisions.clock(), frozen)
        # When refusals stopped is unknown, so the hold lasts QUIET seconds from the restart.
        self.now += QUIET
        restarted.decisions.advance("http://127.0.0.1")
        self.assertEqual(restarted.decisions.clock(), frozen)
        self.assertEqual(saved(), (3 * DAY + QUIET, None))
        self.now += DAY - 1
        restarted.decisions.advance("http://127.0.0.1")
        self.assertEqual(restarted.decisions.status(request_id)["outcome"], "pending")
        self.now += 1
        restarted.decisions.advance("http://127.0.0.1")
        self.assertEqual(restarted.decisions.status(request_id)["outcome"], "timed_out")
        self.release(held)

    def test_a_window_does_not_run_out_while_the_service_is_stopped(self):
        self.start()
        request_id, tokens = self.open_request()
        self.now += LIFETIME - DAY
        # The service is stopped for three days, past the original deadline, as by stopping the VM.
        self.stop()
        self.now += 3 * DAY
        self.start()
        self.assertEqual(self.status(request_id), "pending")
        # The window has the day it had left once QUIET seconds have passed since the start.
        self.now += QUIET + DAY - 1
        self.assertEqual(self.status(request_id), "pending")
        self.assertEqual(self.vote(tokens["primary"], "deny"), 200)
        self.assertEqual(self.status(request_id), "denied")

    def test_a_frozen_or_suspended_service_holds_the_time_it_did_not_run(self):
        self.start()
        request_id, tokens = self.open_request()
        hold = self.server.pairing.decisions.hold
        running = [0.0]
        with hold.lock:
            hold.running, hold.ran = lambda: running[0], 0.0
        self.now += LIFETIME - DAY
        frozen = hold.clock()
        # The process is frozen, or the VM suspended, for three days: both clocks move on together
        # and nothing in the service runs meanwhile.
        with hold.lock:
            running[0] += 3 * DAY
            self.now += 3 * DAY
        self.assertEqual(self.status(request_id), "pending")
        self.assertEqual(hold.clock(), frozen)
        self.now += QUIET + DAY - 1
        self.assertEqual(self.status(request_id), "pending")
        self.assertEqual(self.vote(tokens["backup"], "deny"), 200)
        self.assertEqual(self.status(request_id), "denied")

    def test_a_pause_shorter_than_the_gap_is_not_held(self):
        self.start()
        hold = self.server.pairing.decisions.hold
        running = [0.0]
        with hold.lock:
            hold.running, hold.ran = lambda: running[0], 0.0
        before = hold.clock()
        with hold.lock:
            running[0] += GAP
            self.now += GAP
        self.assertEqual(hold.clock(), before + GAP)

    def test_a_stop_without_a_clean_shutdown_holds_from_the_last_record(self):
        self.start()
        request_id, _ = self.open_request()
        clock = self.server.pairing.decisions.clock
        started = self.now
        # The running service records that it is running within moments, then every ALIVE seconds.
        self.wait_for(lambda: self.alive() == started)
        self.now += ALIVE - 1
        time.sleep(0.6)
        self.assertEqual(self.alive(), started)
        self.now += 1
        self.wait_for(lambda: self.alive() == started + ALIVE)
        # The service is killed ten seconds later, so it records nothing more, and is down a day.
        self.kill()
        self.now += 10
        window = clock() - 10
        self.now += DAY
        # A new start holds from the last record until QUIET seconds after it.
        restarted = Pairing(self.state, clock=lambda: self.now)
        self.assertEqual(restarted.decisions.clock(), window)
        self.now += QUIET
        self.assertEqual(restarted.decisions.clock(), window)
        self.now += 5
        self.assertEqual(restarted.decisions.clock(), window + 5)
        restarted.decisions.advance("http://127.0.0.1")
        self.assertEqual(restarted.decisions.status(request_id)["outcome"], "pending")

    def test_a_second_stop_soon_after_a_start_keeps_the_downtime_held(self):
        self.start()
        request_id, _ = self.open_request()
        self.now += LIFETIME - DAY
        frozen = self.server.pairing.decisions.clock()
        stopped_at = self.now
        self.stop()
        self.now += 3 * DAY
        self.start()
        # The start writes its hold before anything else, then the loop records that it runs.
        self.assertEqual(self.stored("since"), stopped_at)
        self.wait_for(lambda: self.stored("alive") == self.now)
        # Killed seconds later, before the hold ends, and started again.
        self.kill()
        self.now += 5
        restarted = Pairing(self.state, clock=lambda: self.now)
        self.assertEqual(restarted.decisions.clock(), frozen)
        self.now += QUIET
        restarted.decisions.advance("http://127.0.0.1")
        self.assertEqual(restarted.decisions.status(request_id)["outcome"], "pending")
        self.assertEqual(restarted.decisions.clock(), frozen)
        self.now += DAY
        restarted.decisions.advance("http://127.0.0.1")
        self.assertEqual(restarted.decisions.status(request_id)["outcome"], "timed_out")

    def stored(self, column):
        with sqlite3.connect(self.state / "pairing.sqlite3") as db:
            return db.execute(f"SELECT {column} FROM window_hold").fetchone()[0]

    def alive(self):
        return self.stored("alive")

    def test_nothing_times_out_while_a_hold_cannot_be_written(self):
        self.start()
        request_id, _ = self.open_request()
        self.now += LIFETIME
        with patch.object(self.server.pairing.decisions.hold, "settle", side_effect=sqlite3.OperationalError):
            status, _ = self.request("POST", "/requests/site-removal",
                                     {"id": request_id, "domain": "blocked.example"}, owner=True)
            self.assertEqual(status, 503)
            with sqlite3.connect(self.state / "pairing.sqlite3") as db:
                self.assertEqual(db.execute("SELECT outcome FROM requests WHERE id = ?", (request_id,)).fetchone(),
                                 ("pending",))
        self.assertEqual(self.status(request_id), "timed_out")

    def test_check_ins_keep_counting_during_a_hold(self):
        self.start()
        pairing = self.server.pairing
        held = self.slow_bodies()
        frozen = pairing.decisions.clock()
        self.now += DAY
        self.assertEqual(pairing.decisions.clock(), frozen)
        self.assertEqual(pairing.check_ins.clock(), self.now)
        self.release(held)

    def test_the_decision_page_says_a_request_is_gone_only_on_a_403(self):
        self.start()
        status, script = self.request("GET", "/decision.js")
        self.assertEqual(status, 200)
        self.assertIn('if (response.status === 403) return null;', script)
        self.assertIn(".catch(() => show(" + json.dumps(COPY["busy"]) + "));", script)
        self.assertEqual(script.count("This request is no longer available."), 1)

    def test_a_refused_invitation_acceptance_is_recovered_by_sending_it_again(self):
        self.start()
        self.assertEqual(self.request("POST", "/partners/primary", {
            "email": "primary@example.test", "revision": 0}, owner=True)[0], 201)
        held = self.slow_bodies()
        self.assert_refused("/invite/primary")
        self.release(held)
        # The invitation ran out meanwhile. The owner sends it again, and the new link works.
        with sqlite3.connect(self.state / "pairing.sqlite3") as db:
            db.execute("UPDATE invites SET expires_at = 0")
        for path in self.state.joinpath("mail").glob("*.eml"):
            path.unlink()
        self.assertEqual(self.request("POST", "/partners/primary", {
            "email": "primary@example.test", "revision": 1}, owner=True)[0], 201)
        link = self.link(next(self.state.joinpath("mail").glob("*.eml")))
        self.assertEqual(self.request("POST", link.path, {"token": link.fragment}, form=True)[0], 200)


class HoldMigration(unittest.TestCase):
    def test_a_database_from_before_holds_keeps_its_requests_and_starts_with_no_hold(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            Pairing(state, clock=lambda: 0)
            pending, denied = str(uuid4()), str(uuid4())
            with sqlite3.connect(state / "pairing.sqlite3") as db:
                db.execute("DROP TABLE window_hold")
                db.execute("INSERT INTO requests VALUES (?, 'blocked.example', 500, 'pending', 'site-removal')",
                           (pending,))
                db.execute("INSERT INTO requests VALUES (?, 'other.example', 400, 'denied', 'site-removal')",
                           (denied,))
            pairing = Pairing(state, clock=lambda: 100)
            self.assertEqual(pairing.decisions.clock(), 100)
            with sqlite3.connect(state / "pairing.sqlite3") as db:
                self.assertEqual(db.execute("SELECT * FROM window_hold").fetchall(), [(1, 0, None, None)])
                self.assertEqual(sorted(db.execute("SELECT id, deadline, outcome FROM requests")),
                                 sorted([(pending, 500, "pending"), (denied, 400, "denied")]))
            pairing.decisions.advance("http://127.0.0.1")
            self.assertEqual(pairing.decisions.status(pending)["outcome"], "pending")

    def test_a_database_from_before_downtime_was_held_gains_the_record_and_holds_nothing_at_first(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            Pairing(state, clock=lambda: 0)
            with sqlite3.connect(state / "pairing.sqlite3") as db:
                # The table as the first holds stored it, with a finished hold of 50 seconds.
                db.executescript("""
                    DROP TABLE window_hold;
                    CREATE TABLE window_hold (
                        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                        held REAL NOT NULL CHECK (held >= 0),
                        since REAL
                    );
                    INSERT INTO window_hold VALUES (1, 50, NULL);
                """)
            pairing = Pairing(state, clock=lambda: 1000)
            self.assertEqual(pairing.decisions.clock(), 950)
            with sqlite3.connect(state / "pairing.sqlite3") as db:
                self.assertEqual(db.execute("SELECT * FROM window_hold").fetchall(), [(1, 50, None, None)])
                # The same table with a hold open when that version stopped: the hold carries on.
                db.executescript("""
                    DROP TABLE window_hold;
                    CREATE TABLE window_hold (
                        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                        held REAL NOT NULL CHECK (held >= 0),
                        since REAL
                    );
                    INSERT INTO window_hold VALUES (1, 50, 600);
                """)
            pairing = Pairing(state, clock=lambda: 1000)
            self.assertEqual(pairing.decisions.clock(), 550)
            with sqlite3.connect(state / "pairing.sqlite3") as db:
                self.assertEqual(db.execute("SELECT * FROM window_hold").fetchall(), [(1, 50, 600, None)])

    def test_an_open_hold_stored_ahead_of_a_rebooted_clock_holds_from_now(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            Pairing(state, clock=lambda: 0)
            with sqlite3.connect(state / "pairing.sqlite3") as db:
                db.execute("UPDATE window_hold SET held = 0, since = 1000")
            now = [900]
            pairing = Pairing(state, clock=lambda: now[0])
            self.assertEqual(pairing.decisions.clock(), 900)
            now[0] += 30
            self.assertEqual(pairing.decisions.clock(), 900)


if __name__ == "__main__":
    unittest.main()
