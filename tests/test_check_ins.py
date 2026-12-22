from contextlib import closing
from email import policy
from email.parser import BytesParser
from http.client import HTTPConnection
import json
import sqlite3
from pathlib import Path
import tempfile
from threading import Thread
import unittest
from unittest.mock import patch
from urllib.parse import urlencode, urlsplit
from uuid import uuid1, uuid4

from clearpath.check_ins import QUIT_HOLD
from clearpath.decisions import publish_batch
from clearpath.partners import Pairing, PairingServer
from fixtures.partner_mail import plain


DAY = 24 * 60 * 60


class CheckInTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name)
        self.mail = self.state / "mail"
        self.now = 2_000_000_000
        self.start()
        self.addCleanup(self.stop)

    def start(self, *, automatic=True):
        self.server = PairingServer(0, Pairing(self.state, clock=lambda: self.now))
        if not automatic:
            self.server.advance_at = float("inf")
        self.thread = Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def stop(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def request(self, path, payload=None, *, owner=True, form=False):
        headers = {}
        if owner:
            headers["Authorization"] = "Bearer " + (self.state / "owner-key").read_text()
        if payload is not None:
            headers["Content-Type"] = "application/x-www-form-urlencoded" if form else "application/json"
            payload = urlencode(payload) if form else json.dumps(payload)
        with closing(HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)) as connection:
            connection.request("GET" if payload is None else "POST", path, payload, headers)
            response = connection.getresponse()
            return response.status, response.read()

    def invite(self, role):
        self.assertEqual(self.request("/partners/" + role, {
            "email": role + "@example.test", "revision": 0,
        })[0], 201)

    def accept(self, role):
        for path in self.mail.glob("*.eml"):
            mail = self.message(path)
            if mail["To"] == role + "@example.test":
                link = urlsplit(plain(mail).strip().splitlines()[-1])
                self.assertEqual(self.request(link.path, {"token": link.fragment}, owner=False, form=True)[0], 200)
                return
        self.fail("The invitation did not reach the mail sink.")

    @staticmethod
    def message(path):
        return BytesParser(policy=policy.default).parsebytes(path.read_bytes())

    def revision(self):
        status, data = self.request("/check-in")
        self.assertEqual(status, 200)
        reply = json.loads(data)
        self.assertEqual(set(reply), {"revision"})
        return reply["revision"]

    def check_in(self, revision=None, *, complete=True, owner=True):
        return self.request("/check-in", {"revision": revision or self.revision(), "complete": complete},
                            owner=owner)[0]

    def alerts(self):
        # The owners' status request also runs the same advance pass as the idle service.
        self.assertEqual(self.request("/partners")[0], 200)
        return [self.message(path) for path in self.mail.glob("check-in-*/*.eml")]

    def test_24_hours_duplicate_delivery_unauthorized_updates_and_recovery(self):
        for role in ("primary", "backup"):
            self.invite(role)
            self.accept(role)
        self.assertEqual(self.request("/check-in", owner=False)[0], 401)
        first = self.revision()
        self.assertEqual(self.check_in(first), 204)
        second = self.revision()
        self.assertNotEqual(first, second)
        self.now += DAY - 1
        self.assertEqual(self.check_in(first), 204)
        self.assertEqual(self.check_in(second, owner=False), 401)
        self.assertEqual(self.request("/check-in", {"revision": second, "domain": "private.example"})[0], 400)
        for body in ({"revision": second}, {"revision": second, "complete": 1},
                     {"revision": second, "complete": "false"}, {"revision": second, "complete": None},
                     {"revision": second, "complete": True, "browsers": ["Safari"]}):
            self.assertEqual(self.request("/check-in", body)[0], 400, body)
        self.assertEqual(self.revision(), second)
        self.assertEqual(self.alerts(), [])

        self.stop()
        self.now += 1
        self.start()
        self.assertEqual(self.revision(), second)
        for _ in range(2):
            alerts = self.alerts()
            self.assertCountEqual([mail["To"] for mail in alerts], ["primary@example.test", "backup@example.test"])
            for mail in alerts:
                content = plain(mail)
                self.assertIn("hasn't checked in for 24 hours", content)
                self.assertIn("may simply be off", content)
                self.assertIn("check in with", content)
                self.assertNotIn("private.example", mail.as_string())

        self.now += DAY
        self.assertEqual(self.check_in(first), 204)
        self.assertEqual(len(self.alerts()), 2)
        self.assertEqual(self.check_in(second), 204)
        self.now += DAY - 1
        self.assertEqual(len(self.alerts()), 2)
        self.now += 1
        self.assertEqual(len(self.alerts()), 4)

    def test_solo_and_pending_invitations_do_not_generate_alerts(self):
        self.assertEqual(self.request("/setup", {"solo": True})[0], 201)
        self.assertEqual(self.check_in(), 204)
        self.now += DAY * 2
        self.assertEqual(self.alerts(), [])
        self.invite("primary")
        self.assertEqual(self.alerts(), [])
        self.accept("primary")
        self.assertEqual(self.alerts(), [])
        self.now += DAY
        self.assertEqual([mail["To"] for mail in self.alerts()], ["primary@example.test"])

    def test_first_contact_arms_and_recovery_queues_an_unprocessed_outage(self):
        self.invite("primary")
        self.accept("primary")
        self.now += DAY * 2
        self.assertEqual(self.alerts(), [])
        self.assertEqual(self.check_in(), 204)
        revision = self.revision()
        self.stop()
        self.now += DAY
        self.start(automatic=False)
        self.assertEqual(self.check_in(revision), 204)
        self.assertEqual([mail["To"] for mail in self.alerts()], ["primary@example.test"])

    def test_outbox_retry_after_publication_does_not_send_mail_twice(self):
        self.invite("primary")
        self.accept("primary")
        self.assertEqual(self.check_in(), 204)
        batch = self.mail / ("check-in-" + self.revision())
        self.stop()
        self.now += DAY
        self.start(automatic=False)

        def publish_then_fail(path, messages):
            publish_batch(path, messages)
            raise OSError("Interrupted before acknowledging the batch")

        with patch("clearpath.check_ins.publish_batch", side_effect=publish_then_fail) as publish:
            self.assertEqual(len(self.alerts()), 1)
            publish.assert_called_once()
        alert = batch / "primary.eml"
        published = alert.stat()
        self.stop()
        self.start(automatic=False)
        self.assertEqual(len(self.alerts()), 1)
        self.assertEqual(alert.stat().st_ino, published.st_ino)
        self.assertEqual(alert.stat().st_mtime_ns, published.st_mtime_ns)

    def partnered(self, *roles):
        for role in roles or ("primary",):
            self.invite(role)
            self.accept(role)

    def kinds(self):
        """The subject of each check-in email in the outbox, in sorted order."""
        return sorted(mail["Subject"] for mail in self.alerts())

    def test_a_full_window_of_incomplete_check_ins_alerts_once_per_stretch(self):
        self.partnered("primary", "backup")
        hours = 0
        # Hourly incomplete check-ins: nothing until every check-in for 24 hours was incomplete.
        while hours < 24:
            self.assertEqual(self.check_in(complete=False), 204)
            self.assertEqual(self.alerts(), [])
            self.now += 60 * 60
            hours += 1
        self.assertEqual(self.check_in(complete=False), 204)
        alerts = self.alerts()
        self.assertCountEqual([mail["To"] for mail in alerts], ["primary@example.test", "backup@example.test"])
        for mail in alerts:
            self.assertEqual(mail["Subject"], "Clearpath protection is incomplete")
            content = plain(mail)
            self.assertIn("incomplete protection on this Mac for 24 hours", content)
            self.assertIn("a browser's permission is off", content)
            self.assertNotIn("Safari", content)

        # The same stretch never alerts again.
        for _ in range(30):
            self.now += 60 * 60
            self.assertEqual(self.check_in(complete=False), 204)
        self.assertEqual(len(self.alerts()), 2)

        # Complete protection ends the stretch; a new full stretch alerts again.
        self.assertEqual(self.check_in(complete=True), 204)
        self.assertEqual(self.check_in(complete=False), 204)
        self.now += DAY - 1
        self.assertEqual(self.check_in(complete=False), 204)
        self.assertEqual(len(self.alerts()), 2)
        self.now += 1
        self.assertEqual(self.check_in(complete=False), 204)
        self.assertEqual(len(self.alerts()), 4)

    def test_a_complete_check_in_within_the_window_prevents_the_alert(self):
        self.partnered()
        self.assertEqual(self.check_in(complete=False), 204)
        self.now += DAY - 60
        self.assertEqual(self.check_in(complete=True), 204)
        self.now += 60
        self.assertEqual(self.check_in(complete=False), 204)
        self.now += DAY - 1
        self.assertEqual(self.check_in(complete=False), 204)
        self.assertEqual(self.alerts(), [])

    def test_a_stale_check_in_reports_nothing(self):
        self.partnered()
        stale = self.revision()
        self.assertEqual(self.check_in(stale, complete=False), 204)
        self.now += DAY
        # The replayed revision was already used, so it neither reports incomplete nor resets the clock.
        self.assertEqual(self.check_in(stale, complete=False), 204)
        self.assertEqual(self.kinds(), ["Clearpath hasn't checked in"])

    def test_incomplete_and_missed_alerts_are_separate(self):
        # Protection was incomplete when the Mac went quiet: the missed check-in alerts first,
        # and the next incomplete report still counts the whole stretch.
        self.partnered()
        self.assertEqual(self.check_in(complete=False), 204)
        self.now += DAY
        self.assertEqual(self.kinds(), ["Clearpath hasn't checked in"])
        self.now += 60 * 60
        self.assertEqual(self.check_in(complete=False), 204)
        self.assertEqual(self.kinds(), ["Clearpath hasn't checked in", "Clearpath protection is incomplete"])

    def test_the_first_accepted_partner_gets_a_full_incomplete_window(self):
        self.assertEqual(self.request("/setup", {"solo": True})[0], 201)
        self.assertEqual(self.check_in(complete=False), 204)
        self.now += DAY * 2
        self.assertEqual(self.check_in(complete=False), 204)
        self.assertEqual(self.alerts(), [])
        self.partnered()
        self.now += DAY - 1
        self.assertEqual(self.check_in(complete=False), 204)
        self.assertEqual(self.alerts(), [])
        self.now += 1
        self.assertEqual(self.check_in(complete=False), 204)
        self.assertEqual(self.kinds(), ["Clearpath protection is incomplete"])

    def test_weekly_note_says_only_whether_clearpath_checked_in(self):
        self.partnered("primary", "backup")
        self.assertEqual(self.alerts(), [])  # The first pass starts the week.
        for _ in range(7):
            self.assertEqual(self.check_in(complete=False), 204)
            self.now += DAY - 60
        self.assertEqual(self.check_in(complete=True), 204)
        self.now += 7 * 60
        notes = [mail for mail in self.alerts() if mail["Subject"] == "Clearpath weekly note"]
        self.assertCountEqual([mail["To"] for mail in notes], ["primary@example.test", "backup@example.test"])
        for mail in notes:
            self.assertEqual(plain(mail).strip(), "Clearpath checked in this week.")

        # A week with no check-in says so, alongside the missed-check-in alert.
        self.now += 7 * DAY
        self.assertEqual(self.kinds(), ["Clearpath hasn't checked in"] * 2 + ["Clearpath protection is incomplete"] * 2
                         + ["Clearpath weekly note"] * 4)
        missed = [mail for mail in self.alerts() if mail["Subject"] == "Clearpath weekly note"
                  and plain(mail).strip() == "Clearpath didn't check in this week."]
        self.assertCountEqual([mail["To"] for mail in missed], ["primary@example.test", "backup@example.test"])

    def test_weekly_note_needs_an_accepted_partner_and_one_note_covers_a_stopped_service(self):
        self.assertEqual(self.request("/setup", {"solo": True})[0], 201)
        self.assertEqual(self.check_in(), 204)
        self.now += 3 * 7 * DAY
        self.assertEqual(self.alerts(), [])
        self.invite("primary")
        self.now += 7 * DAY
        self.assertEqual(self.alerts(), [])  # A pending invitation gets nothing.
        self.accept("primary")
        self.assertEqual(self.alerts(), [])
        self.assertEqual(self.check_in(), 204)
        self.stop()
        self.now += 3 * 7 * DAY
        self.start(automatic=False)
        notes = [mail for mail in self.alerts() if mail["Subject"] == "Clearpath weekly note"]
        self.assertEqual([plain(mail).strip() for mail in notes], ["Clearpath didn't check in this week."])
        self.now += 7 * DAY - 1
        self.assertEqual(len([m for m in self.alerts() if m["Subject"] == "Clearpath weekly note"]), 1)
        self.now += 1
        self.assertEqual(len([m for m in self.alerts() if m["Subject"] == "Clearpath weekly note"]), 2)

    def test_an_earlier_database_keeps_its_queued_alert(self):
        self.partnered()
        self.stop()
        database = self.state / "pairing.sqlite3"
        with closing(sqlite3.connect(database)) as db, db:
            # The check-in tables as they were before protection status and the weekly note.
            db.execute("DROP TABLE check_in")
            db.execute("DROP TABLE check_in_mail")
            db.execute("""
                CREATE TABLE check_in (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    revision TEXT NOT NULL,
                    last_received REAL,
                    first_partner_since REAL,
                    alerted INTEGER NOT NULL DEFAULT 0 CHECK (alerted IN (0, 1))
                )
            """)
            db.execute("""
                CREATE TABLE check_in_mail (
                    window TEXT NOT NULL,
                    role TEXT NOT NULL CHECK (role IN ('primary', 'backup')),
                    email TEXT NOT NULL,
                    PRIMARY KEY (window, role)
                )
            """)
            window = "5f0c6c8e-2a8a-4c47-9d0b-2a0bbd3c3f1e"
            db.execute("INSERT INTO check_in VALUES (1, ?, ?, ?, 1)", (window, self.now - DAY, self.now - DAY))
            db.execute("INSERT INTO check_in_mail VALUES (?, 'primary', 'primary@example.test')", (window,))
        self.start(automatic=False)
        self.assertEqual(self.kinds(), ["Clearpath hasn't checked in"])
        self.assertTrue((self.mail / ("check-in-" + window) / "primary.eml").is_file())
        self.assertEqual(self.check_in(complete=False), 204)
        self.now += DAY
        self.assertEqual(self.check_in(complete=False), 204)
        self.assertEqual(self.kinds(), ["Clearpath hasn't checked in", "Clearpath hasn't checked in",
                                        "Clearpath protection is incomplete"])

    def uninstall(self, body=None, *, owner=True):
        return self.request("/uninstall", {} if body is None else body, owner=owner)[0]

    def subjects(self):
        """How many check-in emails of each subject are in the outbox."""
        counts = {}
        for subject in self.kinds():
            counts[subject] = counts.get(subject, 0) + 1
        return counts

    def test_the_uninstall_notice_tells_accepted_partners_once_and_stops_check_in_mail(self):
        self.partnered("primary", "backup")
        self.assertEqual(self.check_in(), 204)
        before = self.revision()
        self.assertEqual(self.uninstall(owner=False), 401)
        for body in ({"domain": "private.example"}, {"uninstalled": True}, []):
            self.assertEqual(self.uninstall(body), 400, body)
        self.assertEqual(self.request("/uninstall")[0], 404)
        self.assertEqual(self.alerts(), [])

        self.assertEqual(self.uninstall(), 204)
        notices = self.alerts()
        self.assertCountEqual([mail["To"] for mail in notices], ["primary@example.test", "backup@example.test"])
        for mail in notices:
            self.assertEqual(mail["Subject"], "Clearpath was removed")
            content = plain(mail)
            self.assertTrue(content.startswith("It no longer blocks sites on this Mac."), content)
            self.assertIn("check in with the person you support", content)
        # A repeated notice tells nobody again.
        self.assertEqual(self.uninstall(), 204)
        self.assertEqual(len(self.alerts()), 2)

        # A check-in that started before the notice can't restart the 24 hours.
        self.assertEqual(self.check_in(before), 204)
        self.now += 3 * 7 * DAY
        self.assertEqual(self.subjects(), {"Clearpath was removed": 2})

    def test_a_check_in_after_the_notice_expects_check_ins_again(self):
        self.partnered()
        self.assertEqual(self.check_in(complete=False), 204)
        self.assertEqual(self.uninstall(), 204)
        self.now += 8 * DAY
        self.assertEqual(self.subjects(), {"Clearpath was removed": 1})
        # Clearpath was installed and paired again. Nothing about the time away is alerted, and the
        # incomplete stretch from before the notice was dropped, so this check-in starts a new one.
        self.assertEqual(self.check_in(complete=False), 204)
        self.assertEqual(self.subjects(), {"Clearpath was removed": 1})
        self.now += DAY
        self.assertEqual(self.subjects(), {"Clearpath was removed": 1, "Clearpath hasn't checked in": 1})
        # The weekly note's week started again at that check-in, after more than a week away.
        self.now += 7 * DAY - DAY - 1
        self.assertNotIn("Clearpath weekly note", self.subjects())
        self.now += 1
        self.assertEqual(self.subjects()["Clearpath weekly note"], 1)
        # A later notice tells the partners again.
        self.assertEqual(self.uninstall(), 204)
        self.assertEqual(self.subjects()["Clearpath was removed"], 2)

    def test_without_an_accepted_partner_the_notice_emails_nobody_until_one_accepts(self):
        self.invite("primary")
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.uninstall(), 204)
        self.now += 2 * DAY
        self.assertEqual(self.alerts(), [])
        # A partner who accepts afterwards gets the notice, and nothing else until a check-in.
        self.accept("primary")
        self.now += 2 * DAY
        notices = self.alerts()
        self.assertEqual([(mail["To"], mail["Subject"]) for mail in notices],
                         [("primary@example.test", "Clearpath was removed")])
        # A second partner accepting later is told too, and the first isn't told again.
        self.invite("backup")
        self.accept("backup")
        self.assertCountEqual([(mail["To"], mail["Subject"]) for mail in self.alerts()],
                              [("primary@example.test", "Clearpath was removed"),
                               ("backup@example.test", "Clearpath was removed")])

    def test_the_notice_closes_open_requests_and_partner_changes(self):
        self.partnered("primary", "backup")
        removal = "6b0e7bd1-0a3e-4c1e-9f55-6f7b1a4f3c2d"
        status, body = self.request("/requests/site-removal", {"id": removal, "domain": "blocked.example"})
        self.assertEqual((status, json.loads(body)["outcome"]), (200, "pending"))
        slots = json.loads(self.request("/partners")[1])
        self.assertEqual(self.request("/partners/primary/change", {
            "email": "next@example.test", "revision": slots["primary"]["revision"]})[0], 201)
        links = [urlsplit(plain(self.message(path)).strip().splitlines()[-1])
                 for path in self.mail.glob("*/*.eml") if not path.parent.name.startswith("check-in-")]
        self.assertEqual(len(links), 4)

        self.assertEqual(self.uninstall(), 204)
        status, body = self.request("/requests/site-removal/" + removal)
        self.assertEqual((status, json.loads(body)["outcome"]), (200, "denied"))
        for link in links:
            self.assertEqual(self.request("/decision/confirm", {"token": link.fragment, "choice": "approve"},
                                          owner=False, form=True)[0], 403)
        # Seven days later nothing timed out and nobody was replaced.
        self.now += 8 * DAY
        slots = json.loads(self.request("/partners")[1])
        self.assertEqual(slots["primary"]["email"], "primary@example.test")
        self.assertEqual(slots["primary"]["status"], "accepted")
        self.assertEqual(slots["primary"]["change"], {"email": "next@example.test", "outcome": "denied"})
        self.assertEqual(sorted(path.name for path in self.mail.iterdir() if path.name.endswith(("-expired", "-applied"))), [])
        self.assertEqual(self.subjects(), {"Clearpath was removed": 2})

    def test_a_database_from_before_the_notice_keeps_its_queued_mail(self):
        self.partnered()
        self.stop()
        with closing(sqlite3.connect(self.state / "pairing.sqlite3")) as db, db:
            # check_in_mail as it was before the uninstall notice, with a weekly note waiting.
            db.execute("DROP TABLE check_in_mail")
            db.execute("""
                CREATE TABLE check_in_mail (
                    window TEXT NOT NULL,
                    role TEXT NOT NULL CHECK (role IN ('primary', 'backup')),
                    email TEXT NOT NULL,
                    kind TEXT NOT NULL DEFAULT 'missed'
                        CHECK (kind IN ('missed', 'incomplete', 'weekly', 'weekly-missed')),
                    PRIMARY KEY (window, role)
                )
            """)
            db.execute("INSERT INTO check_in_mail VALUES ('5f0c6c8e-2a8a-4c47-9d0b-2a0bbd3c3f1e', 'primary',"
                       " 'primary@example.test', 'weekly')")
        self.start(automatic=False)
        self.assertEqual(self.subjects(), {"Clearpath weekly note": 1})
        self.assertEqual(self.uninstall(), 204)
        self.assertEqual(self.subjects(), {"Clearpath weekly note": 1, "Clearpath was removed": 1})

    def test_a_request_email_not_yet_in_the_outbox_does_not_follow_the_notice(self):
        self.partnered()
        removal = "0d7f3b5e-8c1a-4e2b-9a6f-3c5d7e9f1a2b"
        with patch("clearpath.decisions.publish_batch", side_effect=OSError("outbox unavailable")):
            status, _ = self.request("/requests/site-removal", {"id": removal, "domain": "blocked.example"})
        self.assertEqual(status, 503)
        self.assertFalse((self.mail / removal).exists())
        self.assertEqual(self.uninstall(), 204)
        self.assertEqual(self.subjects(), {"Clearpath was removed": 1})
        self.assertFalse((self.mail / removal).exists())

    def quit(self, body=None, *, owner=True):
        """POST /quit: the user quit Clearpath."""
        return self.request("/quit", {} if body is None else body, owner=owner)[0]

    def quit_for_good(self):
        """A quit after which Clearpath doesn't open again by itself, so the partners hear of it."""
        self.assertEqual(self.quit(), 204)
        self.now += QUIT_HOLD
        self.alerts()

    def test_a_quit_emails_the_accepted_partners_after_two_minutes_and_only_once_until_a_check_in(self):
        self.partnered("primary", "backup")
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.quit(owner=False), 401)
        for body in ({"quit": True}, {"reason": "user"}, []):
            self.assertEqual(self.quit(body), 400, body)
        self.assertEqual(self.request("/quit")[0], 404)
        self.assertEqual(self.alerts(), [])

        self.assertEqual(self.quit(), 204)
        self.now += QUIT_HOLD - 1
        self.assertEqual(self.alerts(), [], "Clearpath may still open again by itself.")
        self.now += 1
        notices = self.alerts()
        self.assertCountEqual([mail["To"] for mail in notices], ["primary@example.test", "backup@example.test"])
        for mail in notices:
            self.assertEqual(mail["Subject"], "Clearpath was quit")
            content = plain(mail)
            self.assertTrue(content.startswith("When it opens again, you'll get an email saying how long"), content)
            self.assertIn("check in with the person you support", content)
        # A repeat before the next check-in, such as a replay, tells nobody again.
        self.assertEqual(self.quit(), 204)
        self.assertEqual(self.subjects(), {"Clearpath was quit": 2})

        # Reopening checks in, and the partners hear once how long Clearpath was off.
        self.now += 8 * 60 * 60
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.subjects(), {"Clearpath was quit": 2, "Clearpath is running again": 2})
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.subjects(), {"Clearpath was quit": 2, "Clearpath is running again": 2})
        # The next quit is told again.
        self.quit_for_good()
        self.assertEqual(self.subjects(), {"Clearpath was quit": 4, "Clearpath is running again": 2})

    def reopened(self):
        return [mail for mail in self.alerts() if mail["Subject"] == "Clearpath is running again"]

    def test_reopening_after_a_quit_says_how_long_it_was_off_and_whether_protection_is_on(self):
        self.partnered("primary", "backup")
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.quit(), 204)
        self.now += 47 * 60 + 10
        self.assertEqual(self.check_in(complete=True), 204)
        mails = self.reopened()
        self.assertCountEqual([mail["To"] for mail in mails], ["primary@example.test", "backup@example.test"])
        for mail in mails:
            content = plain(mail)
            self.assertTrue(content.startswith("Clearpath opened again 47 minutes after it was quit."), content)
            self.assertIn("The Mac may have been off for some of that time.", content)
            self.assertIn("It reports that protection is on.", content)

        self.now += 60 * 60
        self.assertEqual(self.quit(), 204)
        self.now += 8 * 60 * 60 + 5 * 60
        self.assertEqual(self.check_in(complete=False), 204)
        later = [mail for mail in self.reopened() if "8 hours" in plain(mail)]
        self.assertEqual(len(later), 2)
        for mail in later:
            content = plain(mail)
            self.assertTrue(content.startswith("Clearpath opened again 8 hours and 5 minutes after it was quit."),
                            content)
            self.assertIn("It reports that protection is incomplete", content)

    def test_a_check_in_under_way_at_the_quit_announces_no_reopening(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        # The app fetched a revision for a check-in, then the user quit before it was posted.
        stale = self.revision()
        self.assertEqual(self.quit(), 204)
        self.now += QUIT_HOLD
        self.assertEqual(self.check_in(stale), 204)
        self.assertEqual(self.subjects(), {"Clearpath was quit": 1})
        with closing(sqlite3.connect(self.state / "pairing.sqlite3")) as db:
            self.assertIsNotNone(db.execute("SELECT quit_at FROM check_in").fetchone()[0])
        # The real reopening is still told, once.
        self.now += 30 * 60
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.subjects(), {"Clearpath was quit": 1, "Clearpath is running again": 1})
        self.assertIn("32 minutes", plain(self.reopened()[0]))

    def test_a_partner_removed_after_the_quit_hears_nothing_of_the_reopening(self):
        self.partnered("primary", "backup")
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.quit(), 204)
        with closing(sqlite3.connect(self.state / "pairing.sqlite3")) as db, db:
            db.execute("DELETE FROM invites WHERE role = 'backup'")
        self.now += 10 * 60
        self.assertEqual(self.check_in(), 204)
        self.assertEqual([mail["To"] for mail in self.reopened()], ["primary@example.test"])

    def test_how_long_clearpath_was_off_reads_naturally(self):
        from clearpath.check_ins import duration
        for seconds, text in [
            (0, "less than a minute"), (29, "less than a minute"), (30, "1 minute"), (61, "1 minute"),
            (47 * 60, "47 minutes"), (60 * 60, "1 hour"), (61 * 60, "1 hour and 1 minute"),
            (8 * 3600 + 5 * 60, "8 hours and 5 minutes"), (DAY - 20, "1 day"), (DAY + 3600, "1 day and 1 hour"),
            (3 * DAY + 2 * 3600 + 20 * 60, "3 days and 2 hours"), (3 * DAY + 2 * 3600 + 30 * 60, "3 days and 3 hours"),
        ]:
            self.assertEqual(duration(seconds), text, seconds)

    def test_only_partners_who_heard_of_the_quit_hear_of_the_reopening(self):
        # Without an accepted partner the quit emails nobody, so the reopening does neither, even
        # when a partner accepts in between.
        self.invite("primary")
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.quit(), 204)
        self.accept("primary")
        self.now += 60 * 60
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.alerts(), [])

        # A backup who accepts after the quit hears of neither.
        self.invite("backup")
        self.assertEqual(self.quit(), 204)
        self.accept("backup")
        self.now += 60 * 60
        self.assertEqual(self.check_in(), 204)
        self.assertEqual([mail["To"] for mail in self.reopened()], ["primary@example.test"])

    def test_a_check_in_after_an_uninstall_notice_sends_no_reopening_email(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.quit_for_good()
        self.assertEqual(self.request("/uninstall", {})[0], 204)
        self.now += 60 * 60
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.subjects(), {"Clearpath was quit": 1, "Clearpath was removed": 1})

    def test_a_service_updated_while_a_quit_is_open_still_sends_the_reopening_email(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.quit_for_good()
        self.assertEqual(self.subjects(), {"Clearpath was quit": 1})
        self.stop()
        with closing(sqlite3.connect(self.state / "pairing.sqlite3")) as db, db:
            # As the quit notice left the database, with a weekly note waiting.
            db.execute("DROP TABLE check_in_quit")
            db.execute("DROP TABLE check_in_mail")
            db.execute("""
                CREATE TABLE check_in_mail (
                    window TEXT NOT NULL,
                    role TEXT NOT NULL CHECK (role IN ('primary', 'backup')),
                    email TEXT NOT NULL,
                    kind TEXT NOT NULL DEFAULT 'missed' CHECK (kind IN
                        ('missed', 'incomplete', 'weekly', 'weekly-missed', 'uninstalled', 'quit')),
                    PRIMARY KEY (window, role)
                )
            """)
            db.execute("INSERT INTO check_in_mail VALUES ('5f0c6c8e-2a8a-4c47-9d0b-2a0bbd3c3f1e', 'primary',"
                       " 'primary@example.test', 'weekly')")
        self.start(automatic=False)
        self.now += 20 * 60 - QUIT_HOLD
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.subjects(), {
            "Clearpath was quit": 1, "Clearpath weekly note": 1, "Clearpath is running again": 1,
        })
        self.assertIn("20 minutes", plain(self.reopened()[0]))

    def test_the_missed_check_in_alert_still_follows_24_hours_after_the_last_check_in(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.now += 60 * 60
        self.assertEqual(self.quit(), 204)
        self.now += DAY - 60 * 60 - 1
        self.assertEqual(self.subjects(), {"Clearpath was quit": 1})
        self.now += 1
        self.assertEqual(self.subjects(), {"Clearpath was quit": 1, "Clearpath hasn't checked in": 1})

    def test_a_quit_emails_nobody_without_an_accepted_partner_or_after_an_uninstall(self):
        self.invite("primary")
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.quit(), 204)
        self.assertEqual(self.alerts(), [])
        self.accept("primary")
        self.assertEqual(self.alerts(), [])
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.request("/uninstall", {})[0], 204)
        self.assertEqual(self.quit(), 204)
        self.assertEqual(self.subjects(), {"Clearpath was removed": 1})

    def test_a_database_from_before_the_quit_notice_keeps_its_data_and_queued_mail(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.stop()
        with closing(sqlite3.connect(self.state / "pairing.sqlite3")) as db, db:
            last_received, revision = db.execute("SELECT last_received, revision FROM check_in").fetchone()
            # check_in without quit_at, and check_in_mail as it was before the quit notice, with a
            # weekly note waiting.
            db.execute("ALTER TABLE check_in RENAME TO check_in_now")
            db.execute("""
                CREATE TABLE check_in (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    revision TEXT NOT NULL,
                    last_received REAL,
                    first_partner_since REAL,
                    alerted INTEGER NOT NULL DEFAULT 0 CHECK (alerted IN (0, 1)),
                    incomplete_since REAL,
                    incomplete_alerted INTEGER NOT NULL DEFAULT 0 CHECK (incomplete_alerted IN (0, 1)),
                    week_started REAL,
                    uninstalled_at REAL
                )
            """)
            db.execute("""
                INSERT INTO check_in SELECT singleton, revision, last_received, first_partner_since, alerted,
                    incomplete_since, incomplete_alerted, week_started, uninstalled_at FROM check_in_now
            """)
            db.execute("DROP TABLE check_in_now")
            db.execute("DROP TABLE check_in_mail")
            db.execute("""
                CREATE TABLE check_in_mail (
                    window TEXT NOT NULL,
                    role TEXT NOT NULL CHECK (role IN ('primary', 'backup')),
                    email TEXT NOT NULL,
                    kind TEXT NOT NULL DEFAULT 'missed'
                        CHECK (kind IN ('missed', 'incomplete', 'weekly', 'weekly-missed', 'uninstalled')),
                    PRIMARY KEY (window, role)
                )
            """)
            db.execute("INSERT INTO check_in_mail VALUES ('5f0c6c8e-2a8a-4c47-9d0b-2a0bbd3c3f1e', 'primary',"
                       " 'primary@example.test', 'weekly')")
        self.start(automatic=False)
        with closing(sqlite3.connect(self.state / "pairing.sqlite3")) as db:
            self.assertEqual(db.execute("SELECT last_received, revision, quit_at FROM check_in").fetchone(),
                             (last_received, revision, None))
        self.assertEqual(self.subjects(), {"Clearpath weekly note": 1})
        self.quit_for_good()
        self.assertEqual(self.subjects(), {"Clearpath weekly note": 1, "Clearpath was quit": 1})
        slots = json.loads(self.request("/partners")[1])
        self.assertEqual(slots["primary"]["status"], "accepted")

    def check_in_stopped(self, stop, *, revision=None):
        """A check-in from Clearpath whose run `stop` ended without telling the service."""
        return self.request("/check-in", {"revision": revision or self.revision(), "complete": True,
                                          "stopped": stop})[0]

    def stops(self):
        return [mail for mail in self.alerts() if mail["Subject"] == "Clearpath stopped unexpectedly"]

    def test_an_unexpected_stop_tells_the_partners_once_with_how_long_it_was_off_at_most(self):
        self.partnered("primary", "backup")
        self.assertEqual(self.check_in(), 204)
        self.now += 47 * 60
        stop = str(uuid4())
        self.assertEqual(self.check_in_stopped(stop), 204)
        mails = self.stops()
        self.assertCountEqual([mail["To"] for mail in mails], ["primary@example.test", "backup@example.test"])
        for mail in mails:
            self.assertEqual(plain(mail).strip(),
                "It's running again. It was off for at most 47 minutes, the time since it last checked in.\n"
                "It may have stopped because it force quit, crashed, or the Mac lost power or its internet "
                "connection. Please check in with the person you support.")
        # The answer was lost, so the app reports the same stop again. Nobody hears of it twice.
        self.now += 60 * 60
        self.assertEqual(self.check_in_stopped(stop), 204)
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.subjects(), {"Clearpath stopped unexpectedly": 2})
        # The next stop is told again. Within an hour it would be counted instead.
        self.now += 60 * 60
        self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        self.assertEqual(self.subjects(), {"Clearpath stopped unexpectedly": 4})

    def test_the_longest_it_was_off_rounds_up(self):
        from clearpath.check_ins import at_most
        for seconds, text in [
            (0, "1 minute"), (3, "1 minute"), (60, "1 minute"), (61, "2 minutes"), (47 * 60, "47 minutes"),
            (59 * 60 + 1, "1 hour"), (DAY - 20, "1 day"), (DAY, "1 day"), (DAY + 1, "1 day and 1 hour"),
            (3 * DAY + 2 * 3600 + 60, "3 days and 3 hours"),
        ]:
            self.assertEqual(at_most(seconds), text, seconds)

    def test_a_stop_is_refused_unless_it_is_a_random_id_from_the_owner(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        for stop in (None, True, "", "force quit", str(uuid1()), str(uuid4()).upper(), [str(uuid4())]):
            self.assertEqual(self.check_in_stopped(stop), 400, stop)
        body = {"revision": self.revision(), "complete": True, "stopped": str(uuid4())}
        self.assertEqual(self.request("/check-in", body, owner=False)[0], 401)
        self.assertEqual(self.request("/check-in", {**body, "app": "Safari"})[0], 400)
        self.assertEqual(self.request("/check-in", {"revision": body["revision"], "stopped": body["stopped"]})[0], 400)
        self.assertEqual(self.alerts(), [])

    def test_a_superseded_check_in_keeps_its_stop_for_the_next_one(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        stop, stale = str(uuid4()), self.revision()
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.check_in_stopped(stop, revision=stale), 409)
        self.assertEqual(self.alerts(), [])
        self.assertEqual(self.check_in_stopped(stop), 204)
        self.assertEqual(self.subjects(), {"Clearpath stopped unexpectedly": 1})
        # Once it is recorded, a replay is as harmless as any other.
        self.assertEqual(self.check_in_stopped(stop, revision=stale), 204)
        self.assertEqual(self.subjects(), {"Clearpath stopped unexpectedly": 1})

    def test_a_stop_after_a_quit_the_partners_heard_of_is_covered_by_the_reopening_email(self):
        # The quit notice arrived but its answer was lost, so the app counts the quit as untold.
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.quit(), 204)
        self.now += 20 * 60
        stop = str(uuid4())
        self.assertEqual(self.check_in_stopped(stop), 204)
        self.assertEqual(self.check_in_stopped(stop), 204)
        self.assertEqual(self.subjects(), {"Clearpath was quit": 1, "Clearpath is running again": 1})

    def test_a_stop_told_before_a_quit_keeps_both(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.now += 5 * 60 * 60
        self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        self.quit_for_good()
        self.assertEqual(self.subjects(), {"Clearpath stopped unexpectedly": 1, "Clearpath was quit": 1})
        self.assertIn("5 hours", plain(self.stops()[0]))

    def test_a_stop_before_pairing_without_a_partner_or_after_an_uninstall_emails_nobody(self):
        self.partnered()
        self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        self.assertEqual(self.alerts(), [])
        self.assertEqual(self.request("/uninstall", {})[0], 204)
        self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        self.assertEqual(self.subjects(), {"Clearpath was removed": 1})

    def test_a_stop_without_an_accepted_partner_is_not_told_to_one_who_accepts_later(self):
        self.invite("primary")
        self.assertEqual(self.check_in(), 204)
        stop = str(uuid4())
        self.assertEqual(self.check_in_stopped(stop), 204)
        self.accept("primary")
        self.assertEqual(self.check_in_stopped(stop), 204)
        self.assertEqual(self.alerts(), [])

    def test_a_stop_longer_than_a_day_follows_the_missed_check_in_alert(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.now += DAY + 60 * 60
        self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        self.assertEqual(self.subjects(), {"Clearpath hasn't checked in": 1, "Clearpath stopped unexpectedly": 1})
        self.assertIn("at most 1 day and 1 hour", plain(self.stops()[0]))

    def test_a_quit_that_reopens_itself_sends_one_email_that_says_both(self):
        self.partnered("primary", "backup")
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.quit(), 204)
        self.now += 8
        self.assertEqual(self.check_in(), 204)
        self.now += DAY / 2
        self.assertEqual(self.subjects(), {"Clearpath was quit and reopened": 2})
        self.assertEqual(plain(self.alerts()[0]).strip(),
                         "It was quit, and opened itself again 8 seconds later.\n"
                         "If this keeps happening, please check in with the person you support.")

    def test_a_reopening_the_service_sees_late_sends_the_quit_and_the_reopening(self):
        # The check-in arrives before the service's own pass has told the partners of the quit.
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.stop()
        self.start(automatic=False)
        self.assertEqual(self.quit(), 204)
        self.now += QUIT_HOLD
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.subjects(), {"Clearpath was quit": 1, "Clearpath is running again": 1})

    def test_only_partners_accepted_at_the_quit_hear_that_it_reopened_itself(self):
        self.partnered("primary")
        self.invite("backup")
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.quit(), 204)
        self.accept("backup")
        self.assertEqual(self.check_in(), 204)
        self.assertEqual([mail["To"] for mail in self.alerts()], ["primary@example.test"])

    def test_a_partner_who_accepts_while_a_quit_waits_hears_nothing_of_it(self):
        self.partnered("primary")
        self.invite("backup")
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.quit(), 204)
        self.accept("backup")
        self.now += QUIT_HOLD
        self.assertEqual([mail["To"] for mail in self.alerts()], ["primary@example.test"])

    def test_leaving_right_after_a_quit_sends_only_the_removal(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.quit(), 204)
        self.assertEqual(self.request("/uninstall", {})[0], 204)
        self.now += DAY
        self.assertEqual(self.subjects(), {"Clearpath was removed": 1})

    def test_stops_in_the_hour_after_the_first_are_counted_in_one_email(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.now += 60
        self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        first = {"Clearpath stopped unexpectedly": 1}
        self.assertEqual(self.subjects(), first)
        for _ in range(5):
            self.now += 120
            self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        self.assertEqual(self.quit(), 204)
        self.now += 10
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.subjects(), first)
        self.now += 60 * 60
        self.assertEqual(self.subjects(), {**first, "Clearpath stopped again": 1})
        repeated = [mail for mail in self.alerts() if mail["Subject"] == "Clearpath stopped again"]
        # Five times two minutes at most, and ten seconds, rounded up.
        self.assertEqual(plain(repeated[0]).strip(),
                         "In the last hour, it stopped or was quit 6 more times, and opened again. "
                         "It was off for at most 11 minutes in all.\nPlease check in with the person you support.")
        # While it goes on, once an hour. After a quiet hour, the next is told at once again.
        self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        self.assertEqual(self.subjects(), {**first, "Clearpath stopped again": 1})
        self.now += 60 * 60
        self.assertEqual(self.subjects(), {**first, "Clearpath stopped again": 2})
        self.now += 60 * 60
        self.alerts()
        self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        self.assertEqual(self.subjects(), {"Clearpath stopped unexpectedly": 2, "Clearpath stopped again": 2})

    def test_a_quit_that_does_not_reopen_is_told_even_in_an_hour_of_counted_stops(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        self.quit_for_good()
        self.assertEqual(self.subjects(), {"Clearpath stopped unexpectedly": 1, "Clearpath was quit": 1})

    def test_how_soon_it_opened_again_reads_naturally(self):
        from clearpath.check_ins import quick
        for seconds, text in [(0, "1 second"), (1.4, "1 second"), (8, "8 seconds"), (119.4, "119 seconds")]:
            self.assertEqual(quick(seconds), text)

    def test_a_database_from_before_unexpected_stops_keeps_its_open_quit_and_queued_mail(self):
        self.partnered()
        self.assertEqual(self.check_in(), 204)
        self.quit_for_good()
        self.stop()
        with closing(sqlite3.connect(self.state / "pairing.sqlite3")) as db, db:
            before = db.execute("SELECT last_received, revision, quit_at FROM check_in").fetchone()
            # As the reopening email left it, with one waiting.
            for column in ("stop_reported", "quit_told", "interruption_told", "interruptions", "interrupted_for"):
                db.execute(f"ALTER TABLE check_in DROP COLUMN {column}")
            db.execute("DROP TABLE check_in_mail")
            db.execute("""
                CREATE TABLE check_in_mail (
                    window TEXT NOT NULL,
                    role TEXT NOT NULL CHECK (role IN ('primary', 'backup')),
                    email TEXT NOT NULL,
                    kind TEXT NOT NULL DEFAULT 'missed' CHECK (kind IN
                        ('missed', 'incomplete', 'weekly', 'weekly-missed', 'uninstalled', 'quit', 'reopened')),
                    off_for REAL,
                    complete INTEGER CHECK (complete IN (0, 1)),
                    PRIMARY KEY (window, role)
                )
            """)
            db.execute("INSERT INTO check_in_mail VALUES ('5f0c6c8e-2a8a-4c47-9d0b-2a0bbd3c3f1e', 'primary',"
                       " 'primary@example.test', 'reopened', 180, 1)")
        self.start(automatic=False)
        with closing(sqlite3.connect(self.state / "pairing.sqlite3")) as db:
            self.assertEqual(db.execute("SELECT last_received, revision, quit_at FROM check_in").fetchone(), before)
        self.assertEqual(self.subjects(), {"Clearpath was quit": 1, "Clearpath is running again": 1})
        self.assertIn("3 minutes", plain(self.reopened()[0]))
        # The first stop is the quit that was open. The next is told.
        self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        self.assertEqual(self.check_in_stopped(str(uuid4())), 204)
        self.assertEqual(self.subjects(), {
            "Clearpath was quit": 1, "Clearpath is running again": 2, "Clearpath stopped unexpectedly": 1,
        })
