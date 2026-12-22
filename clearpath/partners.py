"""Single-pairing service. Email goes to a local outbox and, when configured, out over SMTP."""

import argparse
from contextlib import closing
from html import escape
from hmac import compare_digest
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, HTTPServer
import io
import json
import os
from pathlib import Path
import re
import secrets
import socket
import sqlite3
import stat
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit

from .check_ins import CheckIns
from .decisions import (COPY, ICON, LIFETIME, REMOVAL, Decisions, SamePartner, TOKEN, digest, held_by_other, invitation,
                        valid_domain, valid_id)
from .mail import ConfigError, Sender, address, load_config, queued


ROLES = ("primary", "backup")
# Mail that has waited this long in the outbox means sending isn't working, whatever the
# sending thread last reported.
STALE = 15 * 60
# Seconds an answer may take to send.
SEND_TIMEOUT = 5
# Fragments stay in the browser. Only the explicit form submit sends the token.
INVITE_SCRIPT = b"""
const token = location.hash.slice(1);
history.replaceState(null, "", location.pathname);
document.querySelector("input").value = token;
document.querySelector("button").disabled = !/^[A-Za-z0-9_-]{43}$/.test(token);
"""


# The partner pages' one stylesheet and the app icon (the one the emails carry), served from the service itself.
STYLESHEET = Path(__file__).with_name("partner-pages.css").read_bytes()
PAGES = COPY["pages"]


DECISION_SCRIPT = """
const description = document.querySelector("p");
const form = document.querySelector("form");
const input = document.querySelector("input");
const buttons = document.querySelectorAll("button");
const final = document.querySelector("p.note");
let preview = 0;

function showRequest() {
    const current = ++preview;
    const token = location.hash.slice(1);
    history.replaceState(null, "", location.pathname);
    input.value = "";
    buttons.forEach(button => { button.disabled = true; });
    form.hidden = false;
    final.hidden = false;
    const show = text => {
        if (current === preview) description.textContent = text;
    };
    // A link that no longer works offers no answer to give.
    const unavailable = () => {
        if (current !== preview) return;
        form.hidden = true;
        final.hidden = true;
        show(GONE);
    };
    if (!/^[A-Za-z0-9_-]{43}$/.test(token)) {
        unavailable();
        return;
    }
    description.textContent = "Checking your decision link…";
    fetch("/decision/preview", { method: "POST", body: new URLSearchParams({ token }) })
        .then(response => {
            // Only a 403 says the link no longer works. Anything else may be a busy service.
            if (response.status === 403) return null;
            if (!response.ok) throw new Error();
            return response.json();
        })
        .then(request => {
            if (current !== preview) return;
            if (request === null) {
                unavailable();
                return;
            }
            if (form.dataset.kind === "site-removal" && typeof request.domain === "string") {
                description.textContent = "Confirm your decision on the request to unblock " + request.domain +
                    ". The selected block covers the domain and its subdomains.";
            } else if (form.dataset.kind === "partner-change" && typeof request.email === "string") {
                description.textContent = "Confirm your decision on the request to replace the " + request.role +
                    " partner " + request.current + " with " + request.email + ".";
            } else if (form.dataset.kind === "partner-removal" && typeof request.current === "string" &&
                       !("email" in request)) {
                description.textContent = "Confirm your decision on the request to remove the " + request.role +
                    " partner " + request.current + ", with nobody in their place.";
            } else {
                unavailable();
                return;
            }
            input.value = token;
            buttons.forEach(button => { button.disabled = false; });
        })
        .catch(() => show(BUSY));
}
window.addEventListener("hashchange", showRequest);
showRequest();
""".replace("BUSY", json.dumps(COPY["busy"])).replace("GONE", json.dumps(COPY["pages"]["gone"]))


def private_directory(path):
    path.mkdir(mode=0o700, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError("Use a private directory owned by the current user.")


class Pairing:
    def __init__(self, directory, clock=None):
        private_directory(directory)
        self.database = directory / "pairing.sqlite3"
        self.mail = directory / "mail"
        private_directory(self.mail)
        key_file = directory / "owner-key"
        fresh = not key_file.exists() and not self.database.exists()
        if fresh:
            with key_file.open("x", encoding="ascii") as stream:
                stream.write(secrets.token_urlsafe(32))
        self.database_uri = self.database.absolute().as_uri()
        self.owner_key = key_file.read_text(encoding="ascii")
        if not TOKEN.fullmatch(self.owner_key):
            raise ValueError("Invalid owner key.")
        with closing(sqlite3.connect(
            self.database_uri + ("?mode=rwc" if fresh else "?mode=rw"), uri=True
        )) as db:
            if fresh:
                db.execute("""
                    CREATE TABLE invites (
                        role TEXT PRIMARY KEY CHECK (role IN ('primary', 'backup')),
                        email TEXT NOT NULL,
                        revision INTEGER NOT NULL CHECK (revision > 0),
                        token_hash BLOB UNIQUE,
                        expires_at INTEGER,
                        CHECK ((token_hash IS NULL) = (expires_at IS NULL))
                    )
                """)
            else:
                db.execute("SELECT role, email, revision, token_hash, expires_at FROM invites LIMIT 0")
            # An invitation created by an approved partner change keeps the approved address.
            if "approved" not in {column[1] for column in db.execute("PRAGMA table_info(invites)")}:
                db.execute("ALTER TABLE invites ADD COLUMN approved INTEGER NOT NULL DEFAULT 0"
                           " CHECK (approved IN (0, 1))")
            # The revision a slot had when an approved removal emptied it. The next invitation
            # continues from it, so a request made from a screen that still shows the removed
            # partner can't match the new one. No row means the slot never held anyone: revision 0.
            db.execute("""
                CREATE TABLE IF NOT EXISTS emptied_slots (
                    role TEXT PRIMARY KEY CHECK (role IN ('primary', 'backup')),
                    revision INTEGER NOT NULL CHECK (revision > 0)
                )
            """)
            # Finishing setup is recorded once and cannot be undone.
            db.execute("""
                CREATE TABLE IF NOT EXISTS setup (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    completed_at INTEGER NOT NULL,
                    solo INTEGER NOT NULL CHECK (solo IN (0, 1))
                )
            """)
            db.commit()
        self.decisions = Decisions(self.connect, self.mail, clock)
        # Check-ins aren't held: an alert is due when the Mac stops checking in, whatever else happens.
        self.check_ins = CheckIns(self.connect, self.mail, self.decisions.base_clock)

    def connect(self):
        return sqlite3.connect(self.database_uri + "?mode=rw", uri=True)

    def status(self):
        slots = {role: {"status": "empty", "revision": 0} for role in ROLES}
        with closing(self.connect()) as db:
            for role, revision in db.execute("SELECT role, revision FROM emptied_slots"):
                slots[role]["revision"] = revision
            for role, email, revision, expires, approved in db.execute(
                "SELECT role, email, revision, expires_at, approved FROM invites"
            ):
                status = "accepted" if expires is None else (
                    "expired" if expires <= time.time() else "pending"
                )
                slots[role] = {"email": email, "revision": revision, "status": status,
                               "approved": bool(approved)}
            for role, change in self.decisions.changes(db).items():
                slots[role]["change"] = change
        return slots

    def setup(self):
        with closing(self.connect()) as db:
            row = db.execute("SELECT solo FROM setup").fetchone()
        return {"complete": row is not None, "solo": row is not None and bool(row[0])}

    def finish_setup(self, solo):
        """Record setup once. Solo means no partner is invited or accepted."""
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            partnered = db.execute(
                "SELECT 1 FROM invites WHERE expires_at IS NULL OR expires_at > ?", (time.time(),)
            ).fetchone() is not None
            if db.execute("SELECT 1 FROM setup").fetchone() or solo == partnered:
                return False
            db.execute("INSERT INTO setup VALUES (1, ?, ?)", (int(time.time()), int(solo)))
        return True

    def invite(self, role, email, revision, origin):
        token = secrets.token_urlsafe(32)
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            current = db.execute(
                "SELECT revision, token_hash, email, approved FROM invites WHERE role = ?", (role,)
            ).fetchone()
            if current is None:
                emptied = db.execute("SELECT revision FROM emptied_slots WHERE role = ?", (role,)).fetchone()
                if revision != (emptied[0] if emptied else 0):
                    return False
            elif current[0] != revision or current[1] is None:
                return False
            elif current[3] and (email != current[2] or self.decisions.change_open(db)):
                # Only a new partner change can redirect an approved invitation.
                return False
            if held_by_other(db, role, email):
                raise SamePartner
            db.execute("""
                INSERT INTO invites (role, email, revision, token_hash, expires_at) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (role) DO UPDATE SET
                    email = excluded.email, revision = excluded.revision,
                    token_hash = excluded.token_hash, expires_at = excluded.expires_at
                """, (role, email, revision + 1, digest(token),
                      int(time.time()) + LIFETIME))
            self.deliver(role, email, f"{origin}/invite/{role}#{token}")
        return True

    def deliver(self, role, email, link):
        message = invitation(role, email, link)
        # Publish only a complete message. If the database transaction rolls back,
        # the delivered link cannot authorize acceptance.
        with tempfile.NamedTemporaryFile(dir=self.mail, delete=False) as stream:
            draft = Path(stream.name)
            try:
                stream.write(message.as_bytes())
                stream.close()
                draft.rename(draft.with_suffix(".eml"))
            finally:
                draft.unlink(missing_ok=True)

    def wanted(self, path, recipient):
        """Whether an outbox message should still be sent, just before sending it.

        A replaced partner gets neither an alert nor a decision email queued before the change.
        Invitations and notices always go.
        """
        # The kind of message follows from where it was published: check_ins.py writes
        # `check-in-<id>/`, decisions.py writes `<request id>/<role>.eml` for decision emails and
        # `<request id>-expired/` or `-applied/` for notices, and invitations sit at the top level.
        batch = path.parent.name if path.parent.parent == self.mail else None
        if batch is None or not (batch.startswith("check-in-") or valid_id(batch)):
            return True
        with closing(self.connect()) as db:
            partner = db.execute("SELECT 1 FROM invites WHERE token_hash IS NULL AND email = ?",
                                 (recipient,)).fetchone() is not None
            if batch.startswith("check-in-"):
                return partner
            # Still this request's recipient, and still a partner, even if the request was decided.
            return partner and self.decisions.recipient(db, batch, path.stem, recipient)

    def accepted(self, path, recipient):
        """The mail server accepted an outbox message. A decision email can start its window."""
        if path.parent.parent == self.mail and valid_id(path.parent.name):
            self.decisions.accepted(path.parent.name, path.stem, recipient)

    def mail_status(self, sender):
        """`sending`, `failing` or `off`. `sending` only when nothing has failed and nothing has waited
        longer than STALE."""
        if sender is None:
            return "off"
        if sender.ok is not True:
            return "failing"
        try:
            waiting = queued(self.mail)
        except OSError:
            return "failing"
        if waiting and waiting[0][0] < (time.time() - STALE) * 1e9:
            return "failing"
        with closing(self.connect()) as db:
            # Mail the last pass couldn't write to the outbox.
            for table in ("decision_mail", "check_in_mail"):
                if db.execute(f"SELECT 1 FROM {table}").fetchone() is not None:
                    return "failing"
        return "sending"

    def uninstalled(self):
        """Leave Clearpath is removing Clearpath. The first notice emails the accepted partners and
        stops the service expecting check-ins. Every notice closes the open requests. A repeat
        changes nothing else."""
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            self.check_ins.uninstalled(db)
            self.decisions.close_open(db)
        try:
            self.check_ins.deliver()
        except (OSError, sqlite3.Error):
            pass  # The notice is recorded. The service loop retries the durable outbox.

    def quit(self):
        """The user quit Clearpath. The first notice since the last check-in emails the accepted
        partners at once."""
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            self.check_ins.quit(db)
        try:
            self.check_ins.deliver()
        except (OSError, sqlite3.Error):
            pass  # The notice is recorded. The service loop retries the durable outbox.

    def accept(self, role, token):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            updated = db.execute("""
                UPDATE invites SET token_hash = NULL, expires_at = NULL,
                    revision = revision + 1
                WHERE role = ? AND token_hash = ? AND expires_at > ?
            """, (role, digest(token), time.time()))
            if updated.rowcount != 1:
                return False
            self.check_ins.partner_accepted(db, role)
            return True


class Slots:
    """At most `size` taken at once. While all are, the next is refused, and with it perhaps a
    partner's answer, so the decision windows' hold is told."""

    def __init__(self, size, hold):
        self.size = size
        self.hold = hold
        self.taken = 0
        self.condition = threading.Condition()

    def acquire(self):
        with self.condition:
            if self.taken >= self.size:
                return False
            self.taken += 1
            if self.taken == self.size:
                self.hold.refusing(True)
            return True

    def release(self):
        with self.condition:
            if self.taken == self.size:
                self.hold.refusing(False)
            self.taken -= 1
            self.condition.notify_all()

    def wait_until_free(self):
        with self.condition:
            self.condition.wait_for(lambda: self.taken == 0)


class RequestReader(io.RawIOBase):
    """Reads a connection until a fixed deadline, however the bytes are spread out."""

    def __init__(self, connection, deadline):
        super().__init__()
        self.connection = connection
        self.deadline = deadline

    def readable(self):
        return True

    def readinto(self, buffer):
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise socket.timeout("The request took too long to arrive.")
        self.connection.settimeout(remaining)
        try:
            return self.connection.recv_into(buffer)
        finally:
            self.connection.settimeout(SEND_TIMEOUT)


class Handler(BaseHTTPRequestHandler):
    # HTTP/1.0: a connection carries one request, so the connection's deadline is the request's.
    def log_message(self, *_args):
        pass

    def setup(self):
        self.request.settimeout(SEND_TIMEOUT)
        super().setup()
        # The request line, headers and body must all arrive before the deadline, so a client
        # that sends a byte every few seconds can't keep its connection.
        self.rfile.close()
        self.rfile = io.BufferedReader(
            RequestReader(self.connection, time.monotonic() + self.server.request_deadline)
        )
        self.payload = None

    def serialized(self, handle):
        """Do the request's work alone, as one request at a time always has.

        The request has been read before this, and the answer is sent after, so a slow client
        holds only its own connection while the database and outbox see one request at a time.
        """
        connection_writer, self.wfile = self.wfile, io.BytesIO()
        try:
            with self.server.lock:
                handle()
        finally:
            answer, self.wfile = self.wfile.getvalue(), connection_writer
        self.wfile.write(answer)

    def trusted_host(self):
        # The server never uses Host to generate links.
        return self.headers.get_all("Host") == [self.server.authority]

    def respond(self, status, body="", content_type="text/plain"):
        data = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(status)
        charset = "; charset=utf-8" if content_type.startswith("text/") or content_type == "application/json" else ""
        self.send_header("Content-Type", content_type + charset)
        if status != HTTPStatus.NO_CONTENT:
            self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; script-src 'self'; connect-src 'self'; style-src 'self'; "
            "img-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
        )
        self.end_headers()
        self.wfile.write(data)

    def page(self, status, title, content=""):
        title = escape(title)
        self.respond(
            status, f'<!doctype html><html lang="en"><meta charset="utf-8">'
            f'<meta name="viewport" content="width=device-width, initial-scale=1">'
            f'<link rel="stylesheet" href="/style.css">'
            f'<title>{title}</title><main>'
            f'<header><img src="/icon.png" alt="" width="48" height="48"><span>Clearpath</span></header>'
            f'<h1>{title}</h1>{content}</main></html>',
            "text/html",
        )

    def owner(self):
        values = self.headers.get_all("Authorization", [])
        prefix = "Bearer "
        return len(values) == 1 and values[0].startswith(prefix) and compare_digest(
            values[0][len(prefix):].encode("latin-1"), self.server.owner_key
        )

    def read_payload(self):
        """Read a body of an accepted length. Any other body is left unread, and refused later."""
        lengths = self.headers.get_all("Content-Length", [])
        if (self.headers.get("Transfer-Encoding") or len(lengths) != 1
                or not re.fullmatch(r"[0-9]{1,4}", lengths[0])
                or not 0 < int(lengths[0]) <= 2048):
            return None
        payload = self.rfile.read(int(lengths[0]))
        if len(payload) != int(lengths[0]):
            raise ConnectionError
        return payload

    def body(self, content_type):
        if self.payload is None or self.headers.get_content_type() != content_type:
            raise ValueError
        return self.payload.decode("utf-8")

    def role(self, prefix, suffix=""):
        return next((role for role in ROLES if self.path == prefix + role + suffix), None)

    def decision_page(self, title, kind):
        # Deny comes first, with space before Approve, so a mis-tap on a phone can't land on the other.
        self.page(
            HTTPStatus.OK, title,
            '<p>Checking your decision link…</p>'
            f'<form method="post" action="/decision/confirm" data-kind="{kind}">'
            '<input type="hidden" name="token">'
            f'<button name="choice" value="deny" disabled>{escape(PAGES["deny"][kind])}</button>'
            f'<button name="choice" value="approve" disabled>{escape(PAGES["approve"][kind])}</button></form>'
            f'<p class="note">{escape(PAGES["final"])}</p>'
            '<script src="/decision.js" defer></script>',
        )

    def json_form(self, keys, optional=frozenset()):
        try:
            form = json.loads(self.body("application/json"))
        except RecursionError:
            raise ValueError from None
        if not isinstance(form, dict) or set(form) - optional != keys:
            raise ValueError
        return form

    def do_GET(self):
        self.serialized(self.get)

    def do_POST(self):
        # Bodies from anyone but the owner share fewer slots than there are connections, so
        # slow ones can't keep out the app's check-ins and status reads.
        slots = None if self.owner() else self.server.anonymous_bodies
        if slots is not None and not slots.acquire():
            self.close_connection = True
            # The body goes unread, so a browser may show its own error instead of this page.
            self.page(HTTPStatus.SERVICE_UNAVAILABLE, COPY["busy"])
            return
        try:
            self.payload = self.read_payload()
        except OSError:
            # The deadline passed, or the client went away or sent less than it declared:
            # close without an answer.
            self.close_connection = True
            return
        finally:
            if slots is not None:
                slots.release()
        self.serialized(self.post)

    def get(self):
        if not self.trusted_host():
            self.respond(HTTPStatus.BAD_REQUEST)
        elif self.path == "/check-in":
            self.check_in()
        elif self.path in ("/partners", "/setup", "/mail"):
            if not self.owner():
                self.respond(HTTPStatus.UNAUTHORIZED)
                return
            pairing = self.server.pairing
            try:
                if self.path == "/setup":
                    data = json.dumps(pairing.setup())
                elif self.path == "/mail":
                    # Write what is due to the outbox first, so a failure to do that shows too.
                    self.server.advance()
                    data = json.dumps({"status": pairing.mail_status(self.server.sender)})
                else:
                    # Apply any partner change whose seven days have passed before reporting.
                    self.server.advance()
                    data = json.dumps(pairing.status())
            except (OSError, sqlite3.Error, KeyError):
                self.respond(HTTPStatus.SERVICE_UNAVAILABLE)
                return
            self.respond(HTTPStatus.OK, data, "application/json")
        elif self.path == "/invitation.js":
            self.respond(HTTPStatus.OK, INVITE_SCRIPT, "text/javascript")
        elif self.path == "/decision.js":
            self.respond(HTTPStatus.OK, DECISION_SCRIPT, "text/javascript")
        elif self.path == "/style.css":
            self.respond(HTTPStatus.OK, STYLESHEET, "text/css")
        elif self.path == "/icon.png":
            self.respond(HTTPStatus.OK, ICON, "image/png")
        elif self.path == "/decision":
            self.decision_page(PAGES["siteRemoval"], "site-removal")
        elif self.path == "/partner-change":
            self.decision_page(COPY["change"]["page"], "partner-change")
        elif self.path == "/partner-removal":
            self.decision_page(COPY["removal"]["page"], "partner-removal")
        elif self.path.startswith("/requests/site-removal/"):
            self.removal_status(self.path.removeprefix("/requests/site-removal/"))
        elif role := self.role("/invite/"):
            self.page(
                HTTPStatus.OK, COPY["title"],
                f'<p>{escape(COPY["invited"].format(role=role))}</p>'
                + "".join(f'<p class="note">{escape(line)}</p>' for line in PAGES["invitation"]) +
                f'<form method="post" action="/invite/{role}">'
                f'<input type="hidden" name="token">'
                f'<button disabled>{escape(COPY["accept"])}</button></form>'
                '<script src="/invitation.js" defer></script>',
            )
        else:
            self.respond(HTTPStatus.NOT_FOUND)

    def post(self):
        if not self.trusted_host():
            self.respond(HTTPStatus.BAD_REQUEST)
            return
        if self.path == "/check-in":
            self.check_in()
            return
        if self.path == "/requests/site-removal":
            self.submit_removal()
            return
        if self.path in ("/decision/preview", "/decision/confirm"):
            self.submit_decision(preview=self.path.endswith("/preview"))
            return
        if self.path == "/setup":
            self.submit_setup()
            return
        if self.path == "/uninstall":
            self.submit_uninstall()
            return
        if self.path == "/quit":
            self.submit_quit()
            return
        role = self.role("/partners/")
        if role:
            self.submit_invite(role)
            return
        role = self.role("/partners/", "/change")
        if role:
            self.submit_invite(role, change=True)
            return
        role = self.role("/partners/", "/remove")
        if role:
            self.submit_removal_of_partner(role)
            return
        role = self.role("/invite/")
        if role:
            self.submit_acceptance(role)
            return
        self.respond(HTTPStatus.NOT_FOUND)

    def check_in(self):
        if not self.owner():
            self.respond(HTTPStatus.UNAUTHORIZED)
            return
        check_ins = self.server.pairing.check_ins
        try:
            if self.command == "GET":
                revision = check_ins.revision()
            else:
                # Only two facts: the check-in itself says Clearpath is running, and
                # `complete` says whether protection is complete. After Clearpath stopped without
                # telling us, `stopped` adds that, as the random id of the run that ended.
                form = self.json_form({"revision", "complete"}, optional={"stopped"})
                revision, complete = form["revision"], form["complete"]
                if not valid_id(revision) or type(complete) is not bool:
                    raise ValueError
                if "stopped" in form and not valid_id(form["stopped"]):
                    raise ValueError
                if not check_ins.receive(revision, complete, form.get("stopped")):
                    self.respond(HTTPStatus.CONFLICT)
                    return
        except ValueError:
            self.respond(HTTPStatus.BAD_REQUEST)
        except (OSError, sqlite3.Error):
            self.respond(HTTPStatus.SERVICE_UNAVAILABLE)
        else:
            if self.command == "GET":
                self.respond(HTTPStatus.OK, json.dumps({"revision": revision}), "application/json")
            else:
                self.respond(HTTPStatus.NO_CONTENT)

    def submit_setup(self):
        if not self.owner():
            self.respond(HTTPStatus.UNAUTHORIZED)
            return
        try:
            solo = self.json_form({"solo"})["solo"]
            if type(solo) is not bool:
                raise ValueError
            finished = self.server.pairing.finish_setup(solo)
        except ValueError:
            self.respond(HTTPStatus.BAD_REQUEST)
        except sqlite3.Error:
            self.respond(HTTPStatus.SERVICE_UNAVAILABLE)
        else:
            self.respond(HTTPStatus.CREATED if finished else HTTPStatus.CONFLICT)

    def submit_uninstall(self):
        if not self.owner():
            self.respond(HTTPStatus.UNAUTHORIZED)
            return
        try:
            # The notice carries nothing: arriving says Clearpath is being uninstalled.
            self.json_form(set())
            self.server.pairing.uninstalled()
        except ValueError:
            self.respond(HTTPStatus.BAD_REQUEST)
        except sqlite3.Error:
            self.respond(HTTPStatus.SERVICE_UNAVAILABLE)
        else:
            self.respond(HTTPStatus.NO_CONTENT)

    def submit_quit(self):
        if not self.owner():
            self.respond(HTTPStatus.UNAUTHORIZED)
            return
        try:
            # The notice carries nothing: arriving says the user quit Clearpath.
            self.json_form(set())
            self.server.pairing.quit()
        except ValueError:
            self.respond(HTTPStatus.BAD_REQUEST)
        except sqlite3.Error:
            self.respond(HTTPStatus.SERVICE_UNAVAILABLE)
        else:
            self.respond(HTTPStatus.NO_CONTENT)

    def submit_invite(self, role, *, change=False):
        if not self.owner():
            self.respond(HTTPStatus.UNAUTHORIZED)
            return
        try:
            form = self.json_form({"email", "revision"})
            email, revision = address(form["email"]), form["revision"]
            if email is None or type(revision) is not int or not 0 <= revision < 2**63 - 1:
                raise ValueError
            pairing, origin = self.server.pairing, self.server.origin
            if change:
                changed = pairing.decisions.change_partner(role, email, revision, origin)
                if changed:
                    self.server.advance()
            else:
                changed = pairing.invite(role, email, revision, origin)
        except SamePartner:
            # One person can't hold both partner slots.
            self.respond(HTTPStatus.UNPROCESSABLE_ENTITY)
        except ValueError:
            self.respond(HTTPStatus.BAD_REQUEST)
        except (OSError, sqlite3.Error):
            self.respond(HTTPStatus.SERVICE_UNAVAILABLE)
        else:
            self.respond(HTTPStatus.CREATED if changed else HTTPStatus.CONFLICT)

    def submit_removal_of_partner(self, role):
        """Asks the accepted partners to approve removing a partner with nobody in their place."""
        if not self.owner():
            self.respond(HTTPStatus.UNAUTHORIZED)
            return
        try:
            revision = self.json_form({"revision"})["revision"]
            if type(revision) is not int or not 0 <= revision < 2**63 - 1:
                raise ValueError
            pairing = self.server.pairing
            requested = pairing.decisions.change_partner(role, REMOVAL, revision, self.server.origin)
            if requested:
                self.server.advance()
        except ValueError:
            self.respond(HTTPStatus.BAD_REQUEST)
        except (OSError, sqlite3.Error):
            self.respond(HTTPStatus.SERVICE_UNAVAILABLE)
        else:
            self.respond(HTTPStatus.CREATED if requested else HTTPStatus.CONFLICT)

    def submit_acceptance(self, role):
        try:
            form = parse_qs(self.body("application/x-www-form-urlencoded"), strict_parsing=True)
            tokens = form.get("token", [])
            accepted = (set(form) == {"token"} and len(tokens) == 1
                        and TOKEN.fullmatch(tokens[0])
                        and self.server.pairing.accept(role, tokens[0]))
        except ValueError:
            accepted = False
        except sqlite3.Error:
            self.page(HTTPStatus.SERVICE_UNAVAILABLE, COPY["unavailable"])
            return
        if accepted:
            self.page(HTTPStatus.OK, COPY["accepted"], f'<p>{escape(PAGES["acceptedNext"])}</p>')
        else:
            self.page(HTTPStatus.FORBIDDEN, COPY["unavailable"])

    def submit_removal(self):
        if not self.owner():
            self.respond(HTTPStatus.UNAUTHORIZED)
            return
        try:
            form = self.json_form({"id", "domain"})
            if not valid_id(form["id"]) or not valid_domain(form["domain"]):
                raise ValueError
            decisions = self.server.pairing.decisions
            if not decisions.submit(form["id"], form["domain"], self.server.origin):
                self.respond(HTTPStatus.CONFLICT)
                return
        except ValueError:
            self.respond(HTTPStatus.BAD_REQUEST)
            return
        except sqlite3.Error:
            self.respond(HTTPStatus.SERVICE_UNAVAILABLE)
            return
        self.removal_status(form["id"])

    def removal_status(self, request_id):
        if not self.owner():
            self.respond(HTTPStatus.UNAUTHORIZED)
            return
        if not valid_id(request_id):
            self.respond(HTTPStatus.NOT_FOUND)
            return
        decisions = self.server.pairing.decisions
        try:
            decisions.advance(self.server.origin)
            result = decisions.status(request_id)
        except (OSError, sqlite3.Error):
            self.respond(HTTPStatus.SERVICE_UNAVAILABLE)
            return
        if result is None:
            self.respond(HTTPStatus.NOT_FOUND)
        else:
            self.respond(HTTPStatus.OK, json.dumps(result), "application/json")

    def submit_decision(self, *, preview):
        try:
            form = parse_qs(self.body("application/x-www-form-urlencoded"),
                            keep_blank_values=True, strict_parsing=True)
            tokens = form.get("token", [])
            if len(tokens) != 1 or not TOKEN.fullmatch(tokens[0]):
                raise ValueError
            decisions = self.server.pairing.decisions
            if preview and set(form) == {"token"}:
                result = decisions.preview(tokens[0])
                if result is not None:
                    self.respond(HTTPStatus.OK, json.dumps(result), "application/json")
                    return
            if not preview and set(form) == {"token", "choice"}:
                outcome = {("approve",): "approved", ("deny",): "denied"}.get(tuple(form["choice"]))
                kind = outcome and decisions.decide(tokens[0], outcome, self.server.origin)
                if kind:
                    self.page(HTTPStatus.OK, PAGES[outcome], f'<p>{escape(PAGES["next"][kind][outcome])}</p>')
                    return
        except ValueError:
            pass
        except sqlite3.Error:
            self.page(HTTPStatus.SERVICE_UNAVAILABLE, PAGES["notConfirmed"])
            return
        self.page(HTTPStatus.FORBIDDEN, PAGES["gone"])


class PairingServer(HTTPServer):
    # Each connection is read on its own thread, up to this many at once. One more is closed
    # at once, unanswered, rather than waiting behind connections that may be slow on purpose.
    connections = 32
    # Of those, how many may be reading a body sent without the owner key.
    anonymous_body_slots = 16
    # Seconds a connection has to deliver its whole request.
    request_deadline = 10

    def __init__(self, port, pairing, public_origin=None):
        # Before binding, since a failed bind calls server_close.
        # Request work and the idle pass run one at a time under this lock.
        self.lock = threading.Lock()
        self.slots = Slots(self.connections, pairing.decisions.hold)
        self.anonymous_bodies = Slots(self.anonymous_body_slots, pairing.decisions.hold)
        super().__init__(("127.0.0.1", port), Handler)
        self.origin = public_origin or f"http://127.0.0.1:{self.server_port}"
        self.authority = urlsplit(self.origin).netloc
        self.pairing = pairing
        self.owner_key = pairing.owner_key.encode("ascii")
        # The SMTP sender, when one runs. Without one, mail stays in the outbox.
        self.sender = None
        self.advance_at = 0

    def process_request(self, request, client_address):
        if not self.slots.acquire():
            self.shutdown_request(request)
            return
        try:
            threading.Thread(target=self.process_request_thread, args=(request, client_address),
                             daemon=True).start()
        except RuntimeError:
            self.slots.release()
            self.shutdown_request(request)

    def process_request_thread(self, request, client_address):
        try:
            self.finish_request(request, client_address)
        except Exception:
            self.handle_error(request, client_address)
        finally:
            self.shutdown_request(request)
            self.slots.release()

    def server_close(self):
        super().server_close()
        # Wait for connections still open. Each ends within its deadline and the send timeout.
        self.slots.wait_until_free()
        if hasattr(self, "pairing"):  # Not after a failed bind.
            hold = self.pairing.decisions.hold
            try:
                # Any hold first: a record of running written without it would let it be lost.
                hold.settle()
                hold.alive(stopping=True)
            except sqlite3.Error:
                pass  # The last record stands, so the next start holds a little more.

    def service_actions(self):
        # The service is seen running, and a hold that began or ended is written within moments, so
        # a restart keeps it. The lock is taken only when there is something to write.
        hold = self.pairing.decisions.hold
        hold.tick()
        if hold.unsaved() or hold.alive_due():
            with self.lock:
                if hold.unsaved():
                    try:
                        hold.settle()
                    except sqlite3.Error:
                        pass  # Retried on the next turn of the loop. Nothing times out until it is written.
                # Not while a hold is unwritten: a later start would then hold only from this record.
                if not hold.unsaved():
                    try:
                        hold.alive()
                    except sqlite3.Error:
                        pass  # Retried on the next turn. An older record only makes a later start hold more.
        now = time.monotonic()
        if now >= self.advance_at:
            self.advance_at = now + 30
            with self.lock:
                try:
                    self.advance()
                except sqlite3.Error:
                    pass  # Retry without logging private records.

    def advance(self):
        """Resolve expired requests. Undelivered mail stays in the durable outbox for the next try."""
        try:
            self.pairing.decisions.advance(self.origin)
        except OSError:
            pass
        try:
            self.pairing.check_ins.advance()
        except OSError:
            pass

    def handle_error(self, _request, _client_address):
        # Untrusted input and private record details stay out of service logs.
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state-dir", type=Path, required=True)
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--public-origin", help="HTTPS origin supplied by a trusted reverse proxy")
    parser.add_argument("--smtp-config", type=Path,
                        help="JSON file, readable only by this user, for sending the outbox over SMTP")
    args = parser.parse_args()
    if not 0 <= args.port <= 65535:
        parser.error("Port must be between 0 and 65535.")
    if args.public_origin is not None:
        try:
            origin = urlsplit(args.public_origin)
            valid = (origin.scheme == "https" and origin.hostname and origin.username is None
                     and origin.port != 0 and args.public_origin == f"https://{origin.netloc}")
        except ValueError:
            valid = False
        if not valid:
            parser.error("Public origin must be an HTTPS origin without credentials or a path.")
    os.umask(0o077)
    try:
        config = load_config(args.smtp_config) if args.smtp_config is not None else None
    except ConfigError:
        print("Could not read the SMTP configuration. It must be a valid JSON file"
              " owned by this user and readable by no one else.", file=sys.stderr)
        return 1
    try:
        with PairingServer(args.port, Pairing(args.state_dir), args.public_origin) as server:
            # Without SMTP configuration, mail stays in the outbox.
            if config is not None:
                server.sender = Sender(config, server.pairing.mail, gate=server.pairing)
            stop = server.sender.start() if server.sender is not None else None
            print(f"Pairing service listening at {server.origin}", flush=True)
            try:
                server.serve_forever()
            finally:
                if stop is not None:
                    stop.set()
    except (OSError, ValueError, sqlite3.Error):
        print("Could not start the pairing service.", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
