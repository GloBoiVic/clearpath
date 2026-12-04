import email
from http.client import HTTPConnection
import json
from pathlib import Path
import secrets
import sqlite3
import tempfile
from threading import Thread
import unittest
from unittest.mock import patch
from urllib.parse import urlencode, urlsplit
from uuid import uuid4

from clearpath.partners import Pairing, PairingServer
from clearpath.decisions import LIFETIME, QUIET, trusted_clock
from fixtures.mail_sink import accept_all
from fixtures.partner_mail import plain

DAY = 24 * 60 * 60
WEEK = 7 * DAY


class DecisionClockTests(unittest.TestCase):
    def test_wall_clock_steps_do_not_change_deadlines_across_service_restarts_on_same_boot(self):
        with tempfile.TemporaryDirectory() as directory:
            pairing = Pairing(Path(directory), clock=lambda: 1_000)
            with patch("clearpath.decisions.boot_identity", return_value="boot-a"), \
                    patch("clearpath.decisions.time.time", return_value=1_000) as wall, \
                    patch("clearpath.decisions.time.clock_gettime", return_value=50) as elapsed:
                original = trusted_clock(pairing.connect)
                wall.return_value = 3_000_000_000
                elapsed.return_value = 60
                self.assertEqual(original(), 1_010)
                self.assertEqual(trusted_clock(pairing.connect)(), 1_010)
                wall.return_value = 10
                elapsed.return_value = 70
                self.assertEqual(trusted_clock(pairing.connect)(), 1_020)


class RemovalRequests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name)
        self.now = 2_000_000_000
        self.start()

    def start(self):
        self.server = PairingServer(0, Pairing(self.state, clock=lambda: self.now))
        self.thread = Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.stop, self.server, self.thread)

    @staticmethod
    def stop(server, thread):
        server.shutdown()
        server.server_close()
        thread.join()

    def request(self, method, path, body=None, *, owner=False, form=False):
        headers = {}
        if owner:
            headers["Authorization"] = "Bearer " + (self.state / "owner-key").read_text()
        if body is not None:
            headers["Content-Type"] = ("application/x-www-form-urlencoded" if form else "application/json")
            body = urlencode(body) if form else json.dumps(body)
        connection = HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
        try:
            connection.request(method, path, body, headers)
            result = connection.getresponse()
            return result.status, result.read().decode()
        finally:
            connection.close()

    def messages(self, request_id):
        return [email.message_from_bytes(path.read_bytes())
                for path in (self.state / "mail" / request_id).glob("*.eml")]

    def tokens(self, request_id):
        return {message["To"]: urlsplit(plain(message).strip().splitlines()[-1]).fragment
                for message in self.messages(request_id)}

    def partners(self):
        for role in ("primary", "backup"):
            self.assertEqual(self.request("POST", "/partners/" + role, {
                "email": role + "@example.test", "revision": 0,
            }, owner=True)[0], 201)
        for path in self.state.joinpath("mail").glob("*.eml"):
            message = email.message_from_bytes(path.read_bytes())
            link = urlsplit(plain(message).strip().splitlines()[-1])
            self.assertEqual(self.request("POST", link.path, {"token": link.fragment}, form=True)[0], 200)

    def removal(self, request_id, domain="blocked.example", *, owner=True):
        return self.request("POST", "/requests/site-removal", {"id": request_id, "domain": domain}, owner=owner)

    def status(self, request_id, domain="blocked.example"):
        status, body = self.removal(request_id, domain)
        self.assertEqual(status, 200)
        return json.loads(body)["outcome"]

    def vote(self, token, choice):
        return self.request("POST", "/decision/confirm", {"token": token, "choice": choice}, form=True)[0]

    def test_link_open_and_preview_are_read_only_and_first_confirmation_wins(self):
        self.partners()
        request_id = str(uuid4())
        self.assertEqual(self.removal(request_id, owner=False)[0], 401)
        self.assertEqual(self.status(request_id), "pending")
        tokens = self.tokens(request_id)
        self.assertEqual(set(tokens), {"primary@example.test", "backup@example.test"})
        for message in self.messages(request_id):
            content = plain(message)
            self.assertIn("blocked.example", content)
            self.assertIn("the domain and its subdomains", content)
        status, page = self.request("GET", "/decision")
        self.assertEqual(status, 200)
        self.assertIn('action="/decision/confirm"', page)
        status, body = self.request("POST", "/decision/preview", {"token": tokens["backup@example.test"]}, form=True)
        self.assertEqual((status, json.loads(body)), (200, {"domain": "blocked.example"}))
        self.assertEqual(self.status(request_id), "pending")
        self.assertEqual(self.vote(secrets.token_urlsafe(32), "approve"), 403)
        self.assertEqual(self.vote(tokens["backup@example.test"], "deny"), 200)
        self.assertEqual(self.vote(tokens["primary@example.test"], "approve"), 403)
        self.assertEqual(self.vote(tokens["backup@example.test"], "deny"), 403)
        self.assertEqual(self.status(request_id), "denied")
        self.assertEqual(self.removal(request_id, "other.example")[0], 409)
        second = str(uuid4())
        self.assertEqual(self.status(second), "pending")
        self.assertEqual(self.vote(tokens["primary@example.test"], "approve"), 403)
        self.assertEqual(self.status(second), "pending")
        self.assertEqual(self.vote(self.tokens(second)["primary@example.test"], "approve"), 200)
        self.assertEqual(self.status(second), "approved")

    def test_deadline_survives_restart_and_late_tokens_cannot_reverse_it(self):
        solo = str(uuid4())
        self.assertEqual(self.status(solo), "pending")
        self.assertEqual(self.tokens(solo), {})
        self.partners()
        paired = str(uuid4())
        self.assertEqual(self.status(paired), "pending")
        token = self.tokens(paired)["primary@example.test"]
        accept_all(self.server.pairing)
        self.now += 7 * 24 * 60 * 60 - 1
        self.assertEqual(self.status(solo), "pending")
        self.assertEqual(self.status(paired), "pending")
        old = self.server
        self.stop(old, self.thread)
        self.now += 1
        self.start()
        # The second the service was stopped is held, until QUIET seconds after it started again.
        self.assertEqual(self.status(paired), "pending")
        self.assertEqual(self.request("POST", "/decision/preview", {"token": token}, form=True)[0], 200)
        self.now += QUIET + 1
        self.assertEqual(self.vote(token, "deny"), 403)
        self.assertEqual(self.status(solo), "timed_out")
        self.assertEqual(self.status(paired), "timed_out")
        notices = list((self.state / "mail" / (paired + "-expired")).glob("*.eml"))
        self.assertEqual(len(notices), 2)
        for path in notices:
            notice = email.message_from_bytes(path.read_bytes())
            self.assertEqual(notice["Subject"], "Clearpath site removal deadline passed")
            self.assertIn("the request to unblock blocked.example", plain(notice))
        self.now -= 60
        self.assertEqual(self.vote(token, "deny"), 403)
        self.assertEqual(self.status(paired), "timed_out")

    def test_the_window_starts_only_once_every_partner_email_is_accepted(self):
        self.partners()
        request_id = str(uuid4())
        self.assertEqual(self.status(request_id), "pending")
        tokens = self.tokens(request_id)
        batch = self.state / "mail" / request_id
        # In the outbox but never accepted by a mail server: no window, however long it waits.
        self.now += 30 * DAY
        self.assertEqual(self.status(request_id), "pending")
        # One partner's email accepted: that partner can already decide, but nothing times out.
        self.server.pairing.accepted(batch / "primary.eml", "primary@example.test")
        self.now += 30 * DAY
        self.assertEqual(self.status(request_id), "pending")
        status, body = self.request("POST", "/decision/preview", {"token": tokens["primary@example.test"]},
                                    form=True)
        self.assertEqual((status, json.loads(body)), (200, {"domain": "blocked.example"}))
        # Acceptance for an address that isn't this role's partner counts for nothing.
        self.server.pairing.accepted(batch / "backup.eml", "primary@example.test")
        self.now += 30 * DAY
        self.assertEqual(self.status(request_id), "pending")
        # The last partner's email accepted: the seven days start now.
        self.server.pairing.accepted(batch / "backup.eml", "backup@example.test")
        self.now += WEEK - 1
        self.assertEqual(self.status(request_id), "pending")
        self.now += 1
        self.assertEqual(self.status(request_id), "timed_out")

    def test_a_partner_with_an_accepted_email_decides_before_the_window_starts(self):
        self.partners()
        request_id = str(uuid4())
        self.assertEqual(self.status(request_id), "pending")
        token = self.tokens(request_id)["backup@example.test"]
        self.server.pairing.accepted(self.state / "mail" / request_id / "backup.eml", "backup@example.test")
        self.assertEqual(self.vote(token, "deny"), 200)
        self.assertEqual(self.status(request_id), "denied")

    def test_mail_status_needs_the_owner_key_and_says_off_without_smtp(self):
        self.assertEqual(self.request("GET", "/mail")[0], 401)
        status, body = self.request("GET", "/mail", owner=True)
        self.assertEqual((status, json.loads(body)), (200, {"status": "off"}))

    def test_failed_mail_sink_retries_both_messages_and_waits_the_full_window(self):
        self.partners()
        request_id = str(uuid4())
        mail = self.state / "mail"
        offline = self.state / "offline"
        mail.rename(offline)
        self.assertEqual(self.removal(request_id)[0], 503)
        self.now += 8 * 24 * 60 * 60
        offline.rename(mail)
        self.assertEqual(self.status(request_id), "pending")
        tokens = self.tokens(request_id)
        self.assertEqual(len(tokens), 2)
        self.assertEqual(self.status(request_id), "pending")
        self.assertEqual(self.tokens(request_id), tokens)
        self.assertEqual(self.vote(tokens["backup@example.test"], "deny"), 200)
        self.assertEqual(self.status(request_id), "denied")


class WindowMigration(unittest.TestCase):
    def test_requests_saved_before_acceptance_tracking_restart_without_counting_unsent_mail(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            Pairing(state, clock=lambda: 0)
            sent, unsent, queued, solo, denied = (str(uuid4()) for _ in range(5))
            with sqlite3.connect(state / "pairing.sqlite3") as db:
                # The table as it was, when a window started as its email reached the outbox.
                db.executescript("""
                    DROP TABLE decision_recipients;
                    CREATE TABLE decision_recipients (
                        request_id TEXT NOT NULL REFERENCES requests(id),
                        role TEXT NOT NULL CHECK (role IN ('primary', 'backup')),
                        email TEXT NOT NULL,
                        token_hash BLOB UNIQUE,
                        PRIMARY KEY (request_id, role)
                    );
                """)
                for request_id, deadline, outcome in ((sent, 5, "pending"), (unsent, 5, "pending"),
                                                      (queued, None, "pending"), (solo, 5, "pending"),
                                                      (denied, 5, "denied")):
                    db.execute("INSERT INTO requests VALUES (?, 'blocked.example', ?, ?, 'site-removal')",
                               (request_id, deadline, outcome))
                for request_id in (sent, unsent, queued, denied):
                    for role in ("primary", "backup"):
                        db.execute("INSERT INTO decision_recipients VALUES (?, ?, ?, NULL)",
                                   (request_id, role, role + "@example.test"))
                db.execute("INSERT INTO decision_mail VALUES (?, 'primary', 0, x'00')", (queued,))
            # The SMTP sender removed every file but one: the backup's email for `unsent`.
            (state / "mail" / sent).mkdir()
            (state / "mail" / unsent).mkdir()
            (state / "mail" / unsent / "backup.eml").write_bytes(b"")
            Pairing(state, clock=lambda: 100)
            with sqlite3.connect(state / "pairing.sqlite3") as db:
                deadlines = dict(db.execute("SELECT id, deadline FROM requests"))
                accepted = {(request_id, role): at for request_id, role, at in db.execute(
                    "SELECT request_id, role, accepted_at FROM decision_recipients")}
            # Sent mail counts as accepted at the upgrade, and its seven days start again then.
            self.assertEqual(deadlines[sent], 100 + LIFETIME)
            self.assertEqual((accepted[sent, "primary"], accepted[sent, "backup"]), (100, 100))
            # Mail still waiting, in the outbox or the queue, holds the window until it is accepted.
            self.assertIsNone(deadlines[unsent])
            self.assertEqual((accepted[unsent, "primary"], accepted[unsent, "backup"]), (100, None))
            self.assertIsNone(deadlines[queued])
            self.assertEqual((accepted[queued, "primary"], accepted[queued, "backup"]), (None, 100))
            # A request with no partner, or one already decided, keeps what it had.
            self.assertEqual((deadlines[solo], deadlines[denied]), (5, 5))
            self.assertIsNone(accepted[denied, "primary"])

