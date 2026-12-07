"""SMTP delivery of the outbox, tested against a loopback SMTP fixture. Nothing reaches a real mail server."""

import base64
import email
from email import policy
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import re
import smtplib
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from urllib.parse import urlsplit
from uuid import uuid4

from clearpath import mail
from clearpath.decisions import LIFETIME, message, publish_batch
from clearpath.mail import Config, ConfigError, Sender, address, failure, load_config
from clearpath.partners import STALE, Pairing
from fixtures.partner_mail import plain


USERNAME = "fixture-user@example.test"
PASSWORD = "fixture-password-7d1c0f"
SENDER = "clearpath-sender@example.test"


def certificates(directory):
    """A throwaway CA and a server certificate for 127.0.0.1, made with the openssl command."""
    (directory / "ca.cnf").write_text(
        "[req]\ndistinguished_name = dn\nx509_extensions = ext\nprompt = no\n"
        "[dn]\nCN = Clearpath fixture CA\n"
        "[ext]\nbasicConstraints = critical, CA:TRUE\nkeyUsage = critical, keyCertSign, cRLSign\n"
        "subjectKeyIdentifier = hash\n"
    )
    (directory / "leaf.cnf").write_text(
        "[req]\ndistinguished_name = dn\nprompt = no\n[dn]\nCN = 127.0.0.1\n"
    )
    (directory / "leaf.ext").write_text(
        "basicConstraints = critical, CA:FALSE\nkeyUsage = critical, digitalSignature, keyEncipherment\n"
        "extendedKeyUsage = serverAuth\nsubjectAltName = IP:127.0.0.1\n"
        "subjectKeyIdentifier = hash\nauthorityKeyIdentifier = keyid\n"
    )
    for command in (
        ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-config", "ca.cnf",
         "-keyout", "ca.key", "-out", "ca.pem"],
        ["req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "leaf.cnf",
         "-keyout", "leaf.key", "-out", "leaf.csr"],
        ["x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-set_serial", "2",
         "-days", "2", "-extfile", "leaf.ext", "-out", "leaf.pem"],
    ):
        subprocess.run(["openssl", *command], cwd=directory, check=True, capture_output=True)
    return directory / "ca.pem", directory / "leaf.pem", directory / "leaf.key"


class Fixture(socketserver.ThreadingTCPServer):
    """A minimal SMTP server on loopback that records what it receives."""

    daemon_threads = True

    def __init__(self, server_context, *, implicit_tls=False, starttls=True, fail_data=0, drop=False):
        super().__init__(("127.0.0.1", 0), FixtureHandler)
        self.server_context = server_context
        self.implicit_tls = implicit_tls
        self.starttls = starttls
        self.fail_data = fail_data
        self.drop = drop
        self.logins = []
        self.received = []
        self.lock = threading.Lock()
        self.delivered = threading.Condition(self.lock)

    def handle_error(self, request, client_address):
        pass  # A refused handshake is part of the tests that expect it.

    def wait_for(self, count, timeout=20):
        with self.delivered:
            return self.delivered.wait_for(lambda: len(self.received) >= count, timeout)


class FixtureHandler(socketserver.BaseRequestHandler):
    def handle(self):
        self.open = [self.request]
        try:
            self.converse()
        finally:
            for stream in reversed(self.open):
                stream.close()

    def wrap(self, connection):
        connection = self.server.server_context.wrap_socket(connection, server_side=True)
        reader = connection.makefile("rb")
        self.open += [connection, reader]
        return connection, reader

    def converse(self):
        server = self.server
        connection = self.request
        if server.drop:
            connection.close()
            return
        if server.implicit_tls:
            connection, reader = self.wrap(connection)
        else:
            reader = connection.makefile("rb")
            self.open.append(reader)
        secure = server.implicit_tls
        authenticated = False
        envelope = None

        def reply(*lines):
            connection.sendall(b"".join(
                (line[:3] + ("-" if index < len(lines) - 1 else " ") + line[4:] + "\r\n").encode()
                for index, line in enumerate(lines)
            ))

        reply("220 fixture ESMTP")
        while True:
            line = reader.readline()
            if not line:
                return
            command, _, argument = line.decode().rstrip("\r\n").partition(" ")
            command = command.upper()
            if command == "EHLO":
                offers = ["250 fixture"]
                if server.starttls and not secure:
                    offers.append("250 STARTTLS")
                offers += ["250 AUTH PLAIN", "250 8BITMIME"]
                reply(*offers)
            elif command == "STARTTLS" and server.starttls and not secure:
                reply("220 ready for TLS")
                connection, reader = self.wrap(connection)
                secure = True
            elif command == "AUTH" and argument.upper().startswith("PLAIN "):
                _, user, password = base64.b64decode(argument[6:]).decode().split("\0")
                with server.lock:
                    server.logins.append((user, password, secure))
                authenticated = (user, password) == (USERNAME, PASSWORD)
                reply("235 accepted" if authenticated else "535 5.7.8 Username and Password not accepted")
            elif command == "MAIL":
                if not authenticated:
                    reply("530 authentication required")
                    continue
                envelope = (re.search(r"<(.*?)>", argument)[1], [])
                reply("250 ok")
            elif command == "RCPT" and envelope:
                envelope[1].append(re.search(r"<(.*?)>", argument)[1])
                reply("250 ok")
            elif command == "DATA" and envelope and envelope[1]:
                reply("354 go ahead")
                data = b""
                while (chunk := reader.readline()) != b".\r\n":
                    data += chunk[1:] if chunk.startswith(b"..") else chunk
                with server.delivered:
                    if server.fail_data:
                        server.fail_data -= 1
                        reply("451 4.3.0 try again later")
                    else:
                        server.received.append((envelope[0], envelope[1], data))
                        server.delivered.notify_all()
                        reply("250 queued")
                envelope = None
            elif command in ("RSET", "NOOP"):
                envelope = None
                reply("250 ok")
            elif command == "QUIT":
                reply("221 bye")
                return
            else:
                reply("502 not implemented")


class MailTestCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.ca, certificate, key = certificates(Path(directory.name))
        cls.server_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        cls.server_context.load_cert_chain(certificate, key)

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name)
        self.state.chmod(0o700)
        self.outbox = self.state / "mail"
        self.outbox.mkdir(mode=0o700)

    def fixture(self, **options):
        server = Fixture(self.server_context, **options)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server

    def config(self, server, *, security="starttls", password=PASSWORD):
        return Config("127.0.0.1", server.server_address[1], security, USERNAME, SENDER, password)

    def sender(self, server, *, log=None, gate=None, **options):
        return Sender(self.config(server, **options), self.outbox,
                      ssl.create_default_context(cafile=str(self.ca)), log, gate)

    def queue(self, name, to="partner@example.test", body="Open the link.\n\nhttps://example.test/x#token"):
        path = self.outbox / name
        path.write_bytes(message(to, "Clearpath partner invitation", body).as_bytes())
        return path

    def remaining(self):
        return sorted(str(path.relative_to(self.outbox)) for path in self.outbox.rglob("*.eml"))


class AddressTests(unittest.TestCase):
    def test_real_addresses_are_accepted_with_a_normalized_domain(self):
        for value, expected in (
            ("partner@example.test", "partner@example.test"),
            ("First.Last+clearpath@Mail.Example.Test", "First.Last+clearpath@mail.example.test"),
            ("o'neil@example.test", "o'neil@example.test"),
            ("partner@bücher.example.test", "partner@xn--bcher-kva.example.test"),
            ("a" * 64 + "@example.test", "a" * 64 + "@example.test"),
            ("partner@example.test.", "partner@example.test"),
        ):
            with self.subTest(value=value):
                self.assertEqual(address(value), expected)

    def test_unusable_addresses_are_refused(self):
        for value in (
            None, 7, "", "partner", "partner@", "@example.test", "partner@@example.test",
            "two@at@example.test", "partner@localhost", "partner@127.0.0.1", "partner@[127.0.0.1]",
            "first last@example.test", '"quoted"@example.test', ".partner@example.test",
            "partner.@example.test", "par..tner@example.test", "partner@-bad.example.test",
            " partner@example.test", "partner@example.test\r\nBcc: x@example.test",
            "pärtner@example.test", "a" * 65 + "@example.test", "a@" + "b" * 250 + ".test",
            "Partner <partner@example.test>",
        ):
            with self.subTest(value=value):
                self.assertIsNone(address(value))


class ConfigTests(unittest.TestCase):
    values = {"host": "smtp.example.test", "port": 587, "security": "starttls",
              "username": USERNAME, "password": PASSWORD, "from": SENDER}

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "smtp.json"

    def write(self, values, mode=0o600):
        self.path.write_text(json.dumps(values))
        self.path.chmod(mode)

    def assert_refused(self):
        with self.assertRaises(ConfigError) as caught:
            load_config(self.path)
        self.assertEqual(str(caught.exception), "")
        # No chained exception carries the file's contents into a traceback.
        self.assertIsNone(caught.exception.__cause__)
        self.assertTrue(caught.exception.__suppress_context__ or caught.exception.__context__ is None)

    def test_a_private_file_loads_and_hides_the_password(self):
        self.write(self.values)
        config = load_config(self.path)
        self.assertEqual((config.host, config.port, config.security, config.username, config.sender),
                         ("smtp.example.test", 587, "starttls", USERNAME, SENDER))
        self.assertEqual(config.password, PASSWORD)
        self.assertNotIn(PASSWORD, repr(config))
        self.assertNotIn(PASSWORD, str(config))

    def test_a_file_others_can_read_or_write_is_refused(self):
        for mode in (0o640, 0o604, 0o620, 0o602, 0o644):
            with self.subTest(mode=oct(mode)):
                self.write(self.values, mode)
                self.assert_refused()

    def test_symlinks_missing_files_and_directories_are_refused(self):
        self.write(self.values)
        link = self.path.with_name("link.json")
        link.symlink_to(self.path)
        for path in (link, self.path.with_name("missing.json"), self.path.parent):
            with self.subTest(path=path.name), self.assertRaises(ConfigError):
                load_config(path)

    def test_invalid_contents_are_refused_without_revealing_them(self):
        broken = [
            {**self.values, "extra": 1},
            {key: value for key, value in self.values.items() if key != "password"},
            {**self.values, "port": "587"}, {**self.values, "port": True}, {**self.values, "port": 0},
            {**self.values, "port": 65536}, {**self.values, "security": "none"},
            {**self.values, "host": "smtp example"}, {**self.values, "host": ""},
            {**self.values, "from": "Clearpath <x@example.test>"}, {**self.values, "password": ""},
            {**self.values, "password": PASSWORD + "\n"}, {**self.values, "username": None},
            {**self.values, "password": "pässword"},
            [self.values],
        ]
        for values in broken:
            with self.subTest(values=values):
                self.write(values)
                self.assert_refused()
        self.path.write_text("{" + json.dumps(PASSWORD))
        self.assert_refused()
        self.path.write_text(json.dumps({**self.values, "username": "x" * 5000}))
        self.assert_refused()
        self.path.write_text("[" * 2000 + "]" * 2000)
        self.assert_refused()

    def test_an_ip_literal_host_is_accepted(self):
        self.write({**self.values, "host": "127.0.0.1", "security": "tls", "port": 465})
        self.assertEqual(load_config(self.path).host, "127.0.0.1")


class DeliveryTests(MailTestCase):
    def test_starttls_delivers_each_message_and_removes_it_after_acceptance(self):
        server = self.fixture()
        self.queue("tmpinvite.eml", "invited@example.test")
        publish_batch(self.outbox / "request", [
            ("primary", message("primary@example.test", "Clearpath site removal request", "Body").as_bytes()),
            ("backup", message("backup@example.test", "Clearpath site removal request", "Body").as_bytes()),
        ])
        self.assertEqual(self.sender(server).send_pending(), 0)
        self.assertEqual(self.remaining(), [])
        # The empty batch directory stays as a marker against publishing the batch again.
        self.assertTrue((self.outbox / "request").is_dir())
        self.assertEqual(server.logins, [(USERNAME, PASSWORD, True)])
        self.assertCountEqual([(sender, recipients) for sender, recipients, _ in server.received], [
            (SENDER, ["invited@example.test"]), (SENDER, ["primary@example.test"]),
            (SENDER, ["backup@example.test"]),
        ])
        for _, recipients, data in server.received:
            delivered = email.message_from_bytes(data, policy=policy.default)
            self.assertEqual(delivered["From"], f"Clearpath <{SENDER}>")
            self.assertIsNotNone(delivered["Date"])
            self.assertTrue(delivered["Message-ID"].endswith("@example.test>"))
            self.assertEqual(delivered["To"], recipients[0])
            self.assertNotIn(PASSWORD.encode(), data)

    def test_implicit_tls_delivers(self):
        server = self.fixture(implicit_tls=True)
        self.queue("invite.eml")
        self.assertEqual(self.sender(server, security="tls").send_pending(), 0)
        self.assertEqual(len(server.received), 1)
        self.assertEqual(server.logins, [(USERNAME, PASSWORD, True)])
        self.assertEqual(self.remaining(), [])

    def test_a_refused_message_waits_on_its_own_and_is_sent_once_due(self):
        server = self.fixture(fail_data=1)
        self.queue("first.eml", "first@example.test")
        os.utime(self.outbox / "first.eml", (1, 1))
        self.queue("second.eml", "second@example.test")
        sender = self.sender(server)
        self.assertEqual(sender.send_pending(), 1)
        self.assertEqual(self.remaining(), ["first.eml"])
        # Not due yet: the next pass leaves it alone, and new mail still goes out.
        self.queue("third.eml", "third@example.test")
        self.assertEqual(sender.send_pending(), 0)
        self.assertEqual(self.remaining(), ["first.eml"])
        with patch("clearpath.mail.time.monotonic", return_value=time.monotonic() + mail.FIRST_WAIT):
            self.assertEqual(sender.send_pending(), 0)
        self.assertEqual(self.remaining(), [])
        self.assertEqual(sender.retry, {})
        self.assertEqual([recipients for _, recipients, _ in server.received],
                         [["second@example.test"], ["third@example.test"], ["first@example.test"]])

    def test_a_dropped_connection_keeps_every_message(self):
        server = self.fixture(drop=True)
        self.queue("invite.eml")
        with self.assertRaises(smtplib.SMTPServerDisconnected) as caught:
            self.sender(server).send_pending()
        self.assertEqual(failure(caught.exception), "the mail server could not be reached")
        self.assertEqual(self.remaining(), ["invite.eml"])

    def test_a_refused_login_sends_nothing(self):
        server = self.fixture()
        self.queue("invite.eml")
        with self.assertRaises(smtplib.SMTPAuthenticationError) as caught:
            self.sender(server, password="wrong-password-value").send_pending()
        self.assertEqual(failure(caught.exception), "the mail server refused the login")
        self.assertEqual(server.received, [])
        self.assertEqual(self.remaining(), ["invite.eml"])

    def test_a_server_without_starttls_never_receives_the_login(self):
        server = self.fixture(starttls=False)
        self.queue("invite.eml")
        with self.assertRaises(smtplib.SMTPNotSupportedError) as caught:
            self.sender(server).send_pending()
        self.assertEqual(failure(caught.exception), "the mail server does not offer a secure login")
        self.assertEqual(server.logins, [])
        self.assertEqual(self.remaining(), ["invite.eml"])

    def test_an_untrusted_certificate_never_receives_the_login(self):
        server = self.fixture()
        self.queue("invite.eml")
        sender = Sender(self.config(server), self.outbox)  # The system trust store, without the fixture CA.
        with self.assertRaises(ssl.SSLError) as caught:
            sender.send_pending()
        self.assertEqual(failure(caught.exception), "a secure connection to the mail server failed")
        self.assertEqual(server.logins, [])
        self.assertEqual(self.remaining(), ["invite.eml"])

    def test_a_message_without_one_valid_recipient_is_kept(self):
        server = self.fixture()
        (self.outbox / "broken.eml").write_bytes(b"To: a@example.test, b@example.test\nSubject: x\n\nx\n")
        self.queue("good.eml")
        self.assertEqual(self.sender(server).send_pending(), 1)
        self.assertEqual(self.remaining(), ["broken.eml"])
        self.assertEqual(len(server.received), 1)

    def test_temporary_files_and_drafts_are_not_sent(self):
        server = self.fixture()
        (self.outbox / "tmpdraft").write_bytes(b"To: a@example.test\n\nhalf")
        draft = self.outbox / "tmpbatch" / "batch"
        draft.mkdir(parents=True)
        (draft / "primary.eml").write_bytes(message("a@example.test", "x", "x").as_bytes())
        self.assertEqual(self.sender(server).send_pending(), 0)
        self.assertEqual(server.logins, [])
        self.assertEqual(server.received, [])

    def test_empty_batch_markers_are_pruned_after_seven_days(self):
        server = self.fixture()
        old, fresh, full = self.outbox / "old", self.outbox / "fresh", self.outbox / "full"
        for directory in (old, fresh, full):
            directory.mkdir()
        self.queue("full/primary.eml")
        for directory in (old, full):
            os.utime(directory, (1, 1))
        with patch.object(Sender, "connect", side_effect=ConnectionRefusedError):
            with self.assertRaises(ConnectionRefusedError):
                self.sender(server).send_pending()
        self.assertFalse(old.exists())
        self.assertTrue(fresh.is_dir())
        self.assertEqual(self.remaining(), ["full/primary.eml"])


class RetryLoopTests(MailTestCase):
    def run_sender(self, sender):
        stop = sender.start()
        self.addCleanup(stop.set)
        return stop

    def test_a_failed_pass_is_retried_and_logged_without_secrets(self):
        server = self.fixture(fail_data=1)
        self.queue("invite.eml")
        lines = []
        with patch.object(mail, "FIRST_WAIT", 0.05), patch.object(mail, "IDLE", 0.05):
            self.run_sender(self.sender(server, log=lines.append))
            self.assertTrue(server.wait_for(1))
        self.assertEqual(lines, ["Email delivery failed: the mail server refused 1 message(s). "
                                 "Each is retried later, and other mail keeps sending."])
        self.assertEqual(len(server.received), 1)

    def test_a_refused_login_is_retried_and_logged_without_secrets(self):
        server = self.fixture()
        self.queue("invite.eml")
        lines = []
        with patch.object(mail, "FIRST_WAIT", 0.02), patch.object(mail, "LONGEST_WAIT", 0.02):
            self.run_sender(self.sender(server, password="wrong-password-value", log=lines.append))
            deadline = time.monotonic() + 10
            while len(server.logins) < 2 and time.monotonic() < deadline:
                time.sleep(0.01)
        self.assertGreaterEqual(len(server.logins), 2)
        self.assertEqual(lines[0], "Email delivery failed: the mail server refused the login. "
                                   "Retrying in 0.02 seconds.")
        for line in lines:
            self.assertNotIn("wrong-password-value", line)
            self.assertNotIn(USERNAME, line)
        self.assertEqual(server.received, [])


ORIGIN = "https://partners.example.test"
DAY = 24 * 60 * 60


class GateTests(MailTestCase):
    """The service's send gate with real SMTP delivery: what may go out, and what acceptance starts."""

    def setUp(self):
        super().setUp()
        self.now = 2_000_000_000
        self.pairing = Pairing(self.state, clock=lambda: self.now)
        self.decisions = self.pairing.decisions

    def received(self, server):
        return [(recipients[0], email.message_from_bytes(data, policy=policy.default)["Subject"])
                for _, recipients, data in server.received]

    def link(self, path):
        body = plain(email.message_from_bytes(path.read_bytes()))
        return urlsplit(body.strip().splitlines()[-1])

    def partner(self, role, name):
        self.assertTrue(self.pairing.invite(role, name + "@example.test", 0, ORIGIN))
        invitation = next(self.outbox.glob("*.eml"))
        self.assertTrue(self.pairing.accept(role, self.link(invitation).fragment))
        invitation.unlink()

    def deadline(self, request_id):
        with self.pairing.connect() as db:
            return db.execute("SELECT deadline FROM requests WHERE id = ?", (request_id,)).fetchone()[0]

    def removal(self):
        request_id = str(uuid4())
        self.assertTrue(self.decisions.submit(request_id, "blocked.example", ORIGIN))
        self.decisions.advance(ORIGIN)
        return request_id

    def outcome(self, request_id):
        self.decisions.advance(ORIGIN)
        return self.decisions.status(request_id)["outcome"]

    def test_a_failing_send_neither_starts_nor_runs_out_the_window(self):
        self.partner("primary", "primary")
        self.partner("backup", "backup")
        request_id = self.removal()
        server = self.fixture()
        for _ in range(3):
            with self.assertRaises(smtplib.SMTPAuthenticationError):
                self.sender(server, gate=self.pairing, password="wrong-password-value").send_pending()
            self.now += 10 * DAY
            self.assertEqual(self.outcome(request_id), "pending")
        self.assertIsNone(self.deadline(request_id))
        self.assertEqual(server.received, [])
        self.assertEqual(self.sender(server, gate=self.pairing).send_pending(), 0)
        self.assertEqual(self.deadline(request_id), self.now + LIFETIME)
        self.now += LIFETIME - 1
        self.assertEqual(self.outcome(request_id), "pending")
        self.now += 1
        self.assertEqual(self.outcome(request_id), "timed_out")

    def test_a_refused_partner_email_holds_the_window_until_it_is_accepted(self):
        self.partner("primary", "primary")
        self.partner("backup", "backup")
        request_id = self.removal()
        server = self.fixture(fail_data=1)
        sender = self.sender(server, gate=self.pairing)
        self.assertEqual(sender.send_pending(), 1)
        self.assertEqual(len(server.received), 1)
        self.assertIsNone(self.deadline(request_id))
        self.now += 10 * DAY
        self.assertEqual(self.outcome(request_id), "pending")
        sender.retry = {path: (1, 0) for path in sender.retry}  # Due now.
        self.assertEqual(sender.send_pending(), 0)
        self.assertEqual(self.deadline(request_id), self.now + LIFETIME)

    def test_mail_queued_for_a_replaced_partner_is_withdrawn_when_sending_recovers(self):
        self.partner("primary", "old")
        self.partner("backup", "backup")
        checks = self.pairing.check_ins
        checks.receive(checks.revision(), True)
        self.now += DAY
        checks.advance()
        request_id = self.removal()
        # Sending is down while the backup approves replacing the old primary partner.
        self.assertTrue(self.decisions.change_partner("primary", "new@example.test",
                                                       self.pairing.status()["primary"]["revision"], ORIGIN))
        self.decisions.advance(ORIGIN)
        change = next(path for path in self.outbox.glob("*/backup.eml")
                      if email.message_from_bytes(path.read_bytes())["Subject"] == "Clearpath partner change request")
        self.assertTrue(self.decisions.decide(self.link(change).fragment, "approved", ORIGIN))
        server = self.fixture()
        self.assertEqual(self.sender(server, gate=self.pairing).send_pending(), 0)
        self.assertEqual(self.remaining(), [])
        old = sorted(subject for recipient, subject in self.received(server) if recipient == "old@example.test")
        # The old partner hears only that they were replaced: no alert, no removal link naming a
        # site, and no link to the change request that has already been decided.
        self.assertEqual(old, ["Clearpath partner changed"])
        self.assertIn(("backup@example.test", "Clearpath hasn't checked in"), self.received(server))
        self.assertIn(("backup@example.test", "Clearpath site removal request"), self.received(server))
        # The backup's email was the last one the removal waited on.
        self.assertEqual(self.deadline(request_id), self.now + LIFETIME)

    def test_mail_status_says_failing_until_sending_is_known_to_work(self):
        self.assertEqual(self.pairing.mail_status(None), "off")
        server = self.fixture()
        broken = self.sender(server, gate=self.pairing, password="wrong-password-value", log=lambda _: None)
        self.assertEqual(self.pairing.mail_status(broken), "failing")
        self.queue("invite.eml")
        with patch.object(mail, "FIRST_WAIT", 0.02), patch.object(mail, "LONGEST_WAIT", 0.02):
            stop = broken.start()
            deadline = time.monotonic() + 10
            while broken.ok is None and time.monotonic() < deadline:
                time.sleep(0.01)
            stop.set()
        self.assertEqual(self.pairing.mail_status(broken), "failing")
        working = self.sender(server, gate=self.pairing)
        with patch.object(mail, "IDLE", 0.02):
            stop = working.start()
            self.addCleanup(stop.set)
            deadline = time.monotonic() + 10
            while working.ok is not True and time.monotonic() < deadline:
                time.sleep(0.01)
        self.assertEqual(self.pairing.mail_status(working), "sending")
        stop.set()
        # Whatever the sender last said, mail left waiting this long means sending isn't working.
        stale = self.queue("later.eml")
        os.utime(stale, (time.time() - STALE - 1,) * 2)
        self.assertEqual(self.pairing.mail_status(working), "failing")
        stale.unlink()
        self.assertEqual(self.pairing.mail_status(working), "sending")
        # So does mail the service couldn't write to the outbox.
        with self.pairing.connect() as db:
            db.execute("INSERT INTO check_in_mail (window, role, email, kind) VALUES ('window', 'primary', 'p@example.test', 'missed')")
        self.assertEqual(self.pairing.mail_status(working), "failing")


# The real service, with the fixture CA as its only trusted root.
SERVICE = """
import functools, ssl, sys
from clearpath import partners
ssl.create_default_context = functools.partial(ssl.create_default_context, cafile=sys.argv.pop(1))
sys.exit(partners.main())
"""


class ServiceTests(MailTestCase):
    """The real service process, configured for the loopback fixture."""

    def start_service(self, server, *, password=PASSWORD, mode=0o600):
        config = self.state.parent / (self.state.name + "-smtp.json")
        config.write_text(json.dumps({"host": "127.0.0.1", "port": server.server_address[1],
                                      "security": "starttls", "username": USERNAME,
                                      "password": password, "from": SENDER}))
        config.chmod(mode)
        self.addCleanup(config.unlink)
        process = subprocess.Popen(
            [sys.executable, "-c", SERVICE, str(self.ca), "--state-dir", str(self.state), "--port", "0",
             "--smtp-config", str(config)],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        self.addCleanup(lambda: process.poll() is None and process.kill())
        return process

    def stop(self, process):
        process.terminate()
        output, _ = process.communicate(timeout=5)
        return output

    def invite(self, port, address):
        connection = HTTPConnection("127.0.0.1", port, timeout=3)
        try:
            connection.request("POST", "/partners/primary", json.dumps({"email": address, "revision": 0}), {
                "Authorization": "Bearer " + (self.state / "owner-key").read_text(),
                "Content-Type": "application/json",
            })
            return connection.getresponse().status
        finally:
            connection.close()

    def assert_no_secrets(self, output):
        self.assertNotIn(PASSWORD, output)
        self.assertNotIn(USERNAME, output)
        self.assertNotIn("wrong-password-value", output)

    def test_an_invitation_reaches_the_server_and_leaves_the_outbox(self):
        server = self.fixture()
        process = self.start_service(server)
        start = process.stdout.readline()
        port = int(re.fullmatch(r"Pairing service listening at http://127\.0\.0\.1:(\d+)\n", start)[1])
        command = subprocess.run(["ps", "-o", "command=", "-p", str(process.pid)],
                                 capture_output=True, text=True, check=True).stdout
        self.assertNotIn(PASSWORD, command)
        self.assertEqual(self.invite(port, "Invited@Example.Test"), 201)
        self.assertTrue(server.wait_for(1))
        _, recipients, data = server.received[0]
        self.assertEqual(recipients, ["Invited@example.test"])
        self.assertIn(b"/invite/primary#", data)
        deadline = time.monotonic() + 5
        while self.remaining() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertEqual(self.remaining(), [])
        output = self.stop(process)
        self.assertEqual(output, "")
        self.assert_no_secrets(start + output)

    def test_a_refused_login_is_reported_without_secrets_and_mail_is_kept(self):
        server = self.fixture()
        process = self.start_service(server, password="wrong-password-value")
        start = process.stdout.readline()
        port = int(re.fullmatch(r"Pairing service listening at http://127\.0\.0\.1:(\d+)\n", start)[1])
        self.assertEqual(self.invite(port, "invited@example.test"), 201)
        lines = []
        reader = threading.Thread(target=lambda: lines.append(process.stdout.readline()), daemon=True)
        reader.start()
        reader.join(20)
        self.assertEqual(lines, ["Email delivery failed: the mail server refused the login. "
                                 "Retrying in 60 seconds.\n"])
        self.assertTrue(server.logins)
        output = lines[0] + self.stop(process)
        self.assert_no_secrets(start + output)
        self.assertEqual(server.received, [])
        self.assertEqual(len(self.remaining()), 1)

    def mail_status(self, port):
        connection = HTTPConnection("127.0.0.1", port, timeout=3)
        try:
            connection.request("GET", "/mail", headers={
                "Authorization": "Bearer " + (self.state / "owner-key").read_text()})
            result = connection.getresponse()
            self.assertEqual(result.status, 200)
            return json.loads(result.read())["status"]
        finally:
            connection.close()

    def assert_mail_status(self, password, expected):
        server = self.fixture()
        process = self.start_service(server, password=password)
        start = process.stdout.readline()
        port = int(re.fullmatch(r"Pairing service listening at http://127\.0\.0\.1:(\d+)\n", start)[1])
        # With nothing to send, the first pass needs no server, so the status starts as `sending`.
        # A `failing` read later comes from the server, not from the sender not having run yet.
        deadline = time.monotonic() + 10
        while self.mail_status(port) != "sending" and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertEqual(self.mail_status(port), "sending")
        self.assertEqual(self.invite(port, "invited@example.test"), 201)
        # Read the status only once the sender has tried the server with the invitation. It
        # waits up to IDLE (10 seconds) between passes.
        deadline = time.monotonic() + 30
        while (not server.logins or expected == "sending" and self.remaining()) and time.monotonic() < deadline:
            time.sleep(0.05)
        deadline = time.monotonic() + 10
        status = self.mail_status(port)
        while status != expected and time.monotonic() < deadline:
            time.sleep(0.05)
            status = self.mail_status(port)
        self.assertEqual(status, expected)
        self.stop(process)

    def test_the_service_says_its_email_is_going_out_once_mail_is_accepted(self):
        self.assert_mail_status(PASSWORD, "sending")

    def test_the_service_says_its_email_is_failing_after_a_refused_login(self):
        self.assert_mail_status("wrong-password-value", "failing")

    def test_an_unsafe_configuration_stops_startup_without_revealing_it(self):
        server = self.fixture()
        process = self.start_service(server, mode=0o640)
        output, _ = process.communicate(timeout=5)
        self.assertEqual(process.returncode, 1)
        self.assertEqual(output, "Could not read the SMTP configuration. It must be a valid JSON file"
                                 " owned by this user and readable by no one else.\n")
        self.assertEqual(server.logins, [])


class OutboxOnlyTests(unittest.TestCase):
    def test_without_configuration_mail_stays_in_the_outbox(self):
        # The other suites run the service without --smtp-config and read the outbox.
        # Here, nothing listens and nothing tries to: no sender thread starts.
        with patch.object(Sender, "start") as start, tempfile.TemporaryDirectory() as directory, \
                patch.object(sys, "argv", ["partners", "--state-dir", directory, "--port", "0"]), \
                patch("clearpath.partners.PairingServer.serve_forever", side_effect=KeyboardInterrupt), \
                patch("builtins.print"):
            Path(directory).chmod(0o700)
            from clearpath.partners import main
            umask = os.umask(0o022)
            self.addCleanup(os.umask, umask)
            self.assertEqual(main(), 0)
        start.assert_not_called()


if __name__ == "__main__":
    unittest.main()
