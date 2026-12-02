"""Partner addresses, SMTP configuration and delivery of the outbox over SMTP."""

from dataclasses import dataclass, field
from email import message_from_bytes, policy
from email.utils import formataddr, formatdate, getaddresses, make_msgid
import ipaddress
import json
import os
from pathlib import Path
import re
import smtplib
import sqlite3
import ssl
import stat
import sys
import threading
import time

from .decisions import LIFETIME, domain


# RFC 5322 dot-atom local part. Quoted local parts and address literals are refused.
LOCAL = re.compile(r"[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+(?:\.[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+)*", re.ASCII)
KEYS = {"host", "port", "security", "username", "password", "from"}
TIMEOUT = 30
IDLE = 10
FIRST_WAIT = 60
LONGEST_WAIT = 60 * 60


def address(value):
    """The address with its domain normalized, or None when it isn't a usable email address."""
    if not isinstance(value, str) or len(value) > 254 or value.count("@") != 1:
        return None
    local, host = value.split("@")
    if len(local) > 64 or not LOCAL.fullmatch(local):
        return None
    try:
        host = domain(host)
    except ValueError:
        return None
    result = local + "@" + host
    return result if len(result) <= 254 else None


class ConfigError(Exception):
    """The SMTP configuration is missing, unsafe or invalid. It never carries file contents."""


@dataclass(frozen=True)
class Config:
    host: str
    port: int
    security: str  # "starttls" upgrades a plain connection; "tls" starts with TLS.
    username: str
    sender: str
    password: str = field(repr=False)


def text(value, limit):
    # smtplib sends the login as ASCII.
    return isinstance(value, str) and 0 < len(value) <= limit and value.isascii() and value.isprintable()


def valid_host(value):
    if not text(value, 253):
        return False
    try:
        ipaddress.ip_address(value)
        return True
    except ValueError:
        pass
    try:
        return domain(value) == value
    except ValueError:
        return False


def load_config(path):
    """Read a JSON file that only the service user can read. Errors never include its contents."""
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        raise ConfigError from None
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ConfigError
        try:
            content = os.read(descriptor, 4097)
            values = json.loads(content.decode("utf-8")) if len(content) <= 4096 else None
        except (OSError, ValueError, RecursionError):
            raise ConfigError from None
    finally:
        os.close(descriptor)
    if not isinstance(values, dict) or set(values) != KEYS:
        raise ConfigError
    port = values["port"]
    if (not valid_host(values["host"]) or type(port) is not int or not 0 < port < 65536
            or values["security"] not in ("starttls", "tls")
            or not text(values["username"], 254) or not text(values["password"], 1024)
            or not isinstance(values["from"], str) or address(values["from"]) != values["from"]):
        raise ConfigError
    return Config(values["host"], port, values["security"], values["username"],
                  values["from"], values["password"])


def backoff(failures):
    return min(FIRST_WAIT * 2 ** (failures - 1), LONGEST_WAIT)


def failure(error):
    """A fixed description of a failed pass. Server replies and exception text are never shown."""
    if isinstance(error, smtplib.SMTPAuthenticationError):
        return "the mail server refused the login"
    if isinstance(error, smtplib.SMTPNotSupportedError):
        return "the mail server does not offer a secure login"
    if isinstance(error, (ssl.SSLError, ssl.CertificateError)):
        return "a secure connection to the mail server failed"
    if isinstance(error, sqlite3.Error):
        return "the service could not check or record a message"
    return "the mail server could not be reached"


class SendAll:
    """With no service state to consult: every message is wanted, and acceptance records nothing."""

    @staticmethod
    def wanted(_path, _recipient):
        return True

    @staticmethod
    def accepted(_path, _recipient):
        pass


def queued(outbox):
    """Each `.eml` waiting in the outbox with when it was written, oldest first.

    Another thread may send a message while this reads, so one that disappears is left out.
    """
    found = []
    for entry in outbox.iterdir():
        if entry.is_symlink():
            continue
        if entry.suffix == ".eml" and entry.is_file():
            found.append(entry)
        elif entry.is_dir() and not entry.name.startswith("tmp"):
            # A batch directory. publish_batch builds it under a temporary name first.
            found.extend(path for path in entry.glob("*.eml")
                         if path.is_file() and not path.is_symlink())
    written = []
    for path in found:
        try:
            written.append((path.stat().st_mtime_ns, path))
        except FileNotFoundError:
            pass
    return sorted(written, key=lambda item: (item[0], str(item[1])))


class Sender:
    """Delivers each `.eml` in the outbox and removes it only after the server accepts it.

    Delivery is at least once. A crash after the server accepts a message and before its file
    is removed sends the same file again: the same text and the same single-use link, so a
    partner sees a repeated email and nothing else changes.

    The gate decides, just before each send, whether a message is still wanted, and records each
    acceptance. A message no longer wanted is removed unsent. Acceptance is recorded before the
    file is removed, so a failed record sends the message again rather than losing the record.
    """

    def __init__(self, config, outbox, context=None, log=None, gate=None):
        self.config = config
        self.outbox = outbox
        self.gate = gate if gate is not None else SendAll()
        # Whether the latest pass reached the server with no message left waiting after a
        # refusal. None until the first pass ends.
        self.ok = None
        self.context = context if context is not None else ssl.create_default_context()
        self.context.minimum_version = ssl.TLSVersion.TLSv1_2
        self.log = log if log is not None else (lambda line: print(line, file=sys.stderr, flush=True))
        # Refused messages wait on their own schedule, so one cannot hold back the rest.
        self.retry = {}

    def pending(self):
        return [path for _, path in queued(self.outbox)]

    def prune(self):
        # An empty batch directory stays as a marker for seven days, so an outbox transaction
        # that published a batch and then failed to commit cannot publish it a second time.
        for entry in self.outbox.iterdir():
            if (entry.is_dir() and not entry.is_symlink() and not entry.name.startswith("tmp")
                    and entry.stat().st_mtime < time.time() - LIFETIME):
                try:
                    entry.rmdir()
                except OSError:
                    pass  # Not empty: it still holds mail to send.

    def connect(self):
        config = self.config
        # A fixed EHLO name avoids a reverse DNS lookup of this host.
        if config.security == "tls":
            smtp = smtplib.SMTP_SSL(config.host, config.port, local_hostname="localhost",
                                    timeout=TIMEOUT, context=self.context)
        else:
            smtp = smtplib.SMTP(config.host, config.port, local_hostname="localhost", timeout=TIMEOUT)
        try:
            if config.security == "starttls":
                # Raises when the server doesn't offer STARTTLS, so the login never goes out in plain text.
                smtp.starttls(context=self.context)
                smtp.ehlo()
            smtp.login(config.username, config.password)
        except BaseException:
            smtp.close()
            raise
        return smtp

    def envelope(self, path):
        message = message_from_bytes(path.read_bytes(), policy=policy.default)
        recipients = getaddresses(message.get_all("To", []))
        if len(recipients) != 1 or address(recipients[0][1]) != recipients[0][1]:
            raise ValueError("The message needs exactly one valid recipient.")
        del message["From"]
        message["From"] = formataddr(("Clearpath", self.config.sender))
        if message["Date"] is None:
            message["Date"] = formatdate(usegmt=True)
        if message["Message-ID"] is None:
            # An explicit domain avoids the DNS lookup make_msgid would make for this host.
            message["Message-ID"] = make_msgid(domain=self.config.sender.split("@")[1])
        return message, recipients[0][1]

    def send_pending(self):
        """Send what the outbox holds. Returns the number of messages the server refused."""
        self.prune()
        pending = self.pending()
        self.retry = {path: due for path, due in self.retry.items() if path in pending}
        now = time.monotonic()
        paths = [path for path in pending if self.retry.get(path, (0, 0))[1] <= now]
        if not paths:
            return 0
        refused = 0
        with self.connect() as smtp:
            for path in paths:
                # A refused or unreadable message stays and is tried again after its own wait.
                # A connection failure still ends the pass.
                try:
                    message, recipient = self.envelope(path)
                except Exception:
                    message = None
                if message is not None and not self.gate.wanted(path, recipient):
                    path.unlink(missing_ok=True)
                    self.retry.pop(path, None)
                    continue
                if message is not None:
                    try:
                        smtp.send_message(message, self.config.sender, [recipient])
                    except (smtplib.SMTPRecipientsRefused, smtplib.SMTPSenderRefused, smtplib.SMTPDataError):
                        message = None
                if message is None:
                    failures = self.retry.get(path, (0, 0))[0] + 1
                    self.retry[path] = (failures, time.monotonic() + backoff(failures))
                    refused += 1
                    continue
                self.gate.accepted(path, recipient)
                path.unlink()
                self.retry.pop(path, None)
        return refused

    def start(self):
        """Run in a daemon thread. Returns the event that stops it."""
        stop = threading.Event()
        threading.Thread(target=self.run, args=(stop,), name="clearpath-mail", daemon=True).start()
        return stop

    def run(self, stop):
        """Send until stop is set. A failed connection or login waits longer each time, up to an hour."""
        failures = 0
        while not stop.is_set():
            wait = IDLE
            try:
                refused = self.send_pending()
                failures = 0
                self.ok = not self.retry
                if refused:
                    self.log(f"Email delivery failed: the mail server refused {refused} message(s)."
                             " Each is retried later, and other mail keeps sending.")
            except Exception as error:  # Every failure is retried and reported without detail.
                failures += 1
                self.ok = False
                wait = backoff(failures)
                self.log(f"Email delivery failed: {failure(error)}. Retrying in {wait} seconds.")
            stop.wait(wait)
