"""Durable, single-use partner decisions for the loopback pairing service."""

from contextlib import closing
from email.message import EmailMessage
import hashlib
from html import escape
import ipaddress
import json
import re
import secrets
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from uuid import UUID, uuid4



COPY = json.loads(Path(__file__).with_name("partner-copy.json").read_text(encoding="utf-8"))
LIFETIME = 7 * 24 * 60 * 60
TOKEN = re.compile(r"[A-Za-z0-9_-]{43}", re.ASCII)
# Partner changes reuse the request record. Their subject lives in partner_changes.
PENDING = "SELECT id FROM requests WHERE outcome = 'pending'"
# The partner_changes address of a removal. No partner address is empty.
REMOVAL = ""
# Seconds a hold lasts after the service stops refusing, so the brief gaps between someone's
# reopened connections don't end it.
QUIET = 60
# How often, in seconds on the decision clock, the running service records that it is running.
ALIVE = 30
# Seconds the running service may go unseen before it counts as stopped: a frozen process or a
# suspended VM. Its loop looks every half second, and a single shorter pause mostly delays answers,
# since connections wait for it.
GAP = 10


class SamePartner(Exception):
    """One address would hold both partner slots."""


def held_by_other(db, role, email):
    """Whether the other slot has this address, ignoring case: invited, accepted, or the address a
    pending change would give it."""
    other = "backup" if role == "primary" else "primary"
    rows = db.execute("SELECT email FROM invites WHERE role = ?", (other,)).fetchall()
    rows += db.execute(
        f"SELECT email FROM partner_changes WHERE role = ? AND request_id IN ({PENDING})", (other,)
    ).fetchall()
    return any(row[0] != REMOVAL and row[0].casefold() == email.casefold() for row in rows)


# The app icon travels inside each email, so opening one loads nothing from a server.
ICON = Path(__file__).with_name("partner-icon.png").read_bytes()
ICON_ID = "partner-icon@clearpath.invalid"
# The partner pages' reference colors (partner-pages.css), and the text on the accent button.
LIGHT = {"text": "#19191B", "ground": "#F5F5F7", "accent": "#005CC5", "on_accent": "#FFFFFF"}
DARK = {"text": "#F5F5F7", "ground": "#242426", "accent": "#77B7FF", "on_accent": "#19191B"}


def message(address, subject, content, link=None, label=None):
    """A partner email: the plain text, then the link on its own line. Mail apps that can show
    HTML show the same words styled like the partner pages, with the link as a button."""
    if (link is None) != (label is None):
        raise ValueError("A link needs a button label, and a label needs a link.")
    result = EmailMessage()
    result["From"] = "clearpath@example.test"
    result["To"] = address
    result["Subject"] = subject
    result.set_content(content if link is None else f"{content}\n\n{link}", cte="8bit")
    result.add_alternative(styled(subject, content, link, label), subtype="html", cte="quoted-printable")
    related = result.get_payload()[1]
    related.add_related(ICON, "image", "png", cid=f"<{ICON_ID}>", disposition="inline", filename="clearpath.png")
    related.set_param("type", "text/html")
    return result


def styled(subject, content, link, label):
    """The HTML version, as docs/DESIGN.md describes it. Every value is escaped."""
    light, dark, h = LIGHT, DARK, escape
    lines = "".join(f'<p style="margin:0 0 16px">{h(line)}</p>\n' for line in content.split("\n") if line)
    button = "" if link is None else (
        f'<a class="cp-button" href="{h(link)}" style="display:block;margin-top:24px;padding:12px 16px;'
        f'border-radius:12px;background:{light["accent"]};color:{light["on_accent"]};font-weight:600;'
        f'text-align:center;text-decoration:none">{h(label)}</a>\n')
    return f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<meta name="supported-color-schemes" content="light dark">
<title>{h(subject)}</title>
<style>
@media (prefers-color-scheme: dark) {{
  .cp-ground {{ background: {dark["ground"]} !important; color: {dark["text"]} !important; }}
  .cp-button {{ background: {dark["accent"]} !important; color: {dark["on_accent"]} !important; }}
}}
</style>
</head>
<body class="cp-ground" style="margin:0;padding:0;background:{light["ground"]}">
<div class="cp-ground" style="background:{light["ground"]};color:{light["text"]};
font:17px/1.45 system-ui, -apple-system, sans-serif;-webkit-text-size-adjust:100%">
<div style="max-width:32rem;margin:0 auto;padding:24px 16px 48px">
<div style="margin:0 0 24px;font-weight:600"><img src="cid:{ICON_ID}" width="48" height="48" alt=""
style="vertical-align:middle;margin-right:12px;border:0">Clearpath</div>
<h1 style="margin:0 0 12px;font-size:28px;line-height:1.2;font-weight:700">{h(subject)}</h1>
{lines}{button}</div>
</div>
</body>
</html>
"""


def invitation(role, address, link):
    invited = COPY["invited"].format(role=role)
    return message(address, COPY["title"], f"{invited}. {COPY['email']}", link, COPY["review"])


def publish_batch(batch, messages):
    # A complete batch is visible at its stable path even if the outbox
    # transaction is interrupted before it acknowledges delivery.
    if not batch.is_dir():
        with tempfile.TemporaryDirectory(dir=batch.parent) as directory:
            draft = Path(directory) / "batch"
            draft.mkdir(mode=0o700)
            for role, content in messages:
                (draft / (role + ".eml")).write_bytes(content)
            draft.rename(batch)


def digest(token):
    return hashlib.sha256(token.encode("ascii")).digest()


def valid_id(value):
    if not isinstance(value, str) or len(value) != 36:
        return False
    try:
        parsed = UUID(value)
        return parsed.version == 4 and str(parsed) == value
    except ValueError:
        return False


def domain(value):
    """A normalized domain rule, as the app's block list stores it. Raises ValueError otherwise."""
    if not isinstance(value, str) or value != value.strip():
        raise ValueError("expected a domain without surrounding whitespace")
    value = value.removesuffix(".").lower()
    try:
        value = value.encode("idna").decode("ascii")
    except UnicodeError as exc:
        raise ValueError("invalid IDN") from exc
    if len(value) > 253 or "." not in value:
        raise ValueError("expected a qualified domain")
    if any(not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", x)
           for x in value.split(".")):
        raise ValueError("invalid domain label")
    try:
        ipaddress.ip_address(value)
    except ValueError:
        return value
    raise ValueError("IP literals are not domain rules")

def valid_domain(value):
    try:
        return (isinstance(value, str) and value.isascii()
                and len(value) <= 253 and domain(value) == value)
    except ValueError:
        return False


def boot_identity():
    try:
        if sys.platform == "darwin":
            boot = subprocess.check_output(
                ["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"],
                stderr=subprocess.DEVNULL, text=True, timeout=2,
            )
        else:
            boot = Path("/proc/sys/kernel/random/boot_id").read_text()
        return str(UUID(boot.strip()))
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def trusted_clock(connect):
    # Use trusted UTC to anchor a service-host boot. Within that boot, a wall
    # clock step cannot change the window, even across a service restart.
    boot = boot_identity()
    clock_id = getattr(time, "CLOCK_BOOTTIME", time.CLOCK_MONOTONIC)

    def elapsed():
        return time.clock_gettime(clock_id)

    epoch, anchor = time.time(), elapsed()
    if boot is not None:
        with closing(connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("INSERT OR IGNORE INTO decision_clock VALUES (1, ?, ?, ?)", (boot, epoch, anchor))
            saved_boot, saved_epoch, saved_anchor = db.execute(
                "SELECT boot, epoch, anchor FROM decision_clock"
            ).fetchone()
            if saved_boot == boot:
                epoch, anchor = saved_epoch, saved_anchor
            else:
                db.execute("UPDATE decision_clock SET boot = ?, epoch = ?, anchor = ?", (boot, epoch, anchor))
    return lambda: epoch + (elapsed() - anchor)


class Hold:
    """Decision windows don't count time when partners' answers may have been refused.

    The service refuses a connection when all its connections are taken, and a body sent without
    the owner key when all the slots for those are taken. A partner's answer is such a body. From
    when either fills until QUIET seconds after neither is full, the clock decision windows run
    on stands still, so nobody can run a window out by keeping partners away. A stopped service
    refuses everyone, so the time from when it last recorded it was running until QUIET seconds
    after it starts again is held too, and so is any stretch of more than GAP seconds in which a
    running service didn't run, until QUIET seconds after. A hold has no limit.
    """

    def __init__(self, connect, clock):
        self.connect = connect
        self.base = clock
        # Time that keeps counting while the process is frozen or the machine is suspended.
        clock_id = getattr(time, "CLOCK_BOOTTIME", time.CLOCK_MONOTONIC)
        self.running = lambda: time.clock_gettime(clock_id)
        self.ran = self.running()
        self.lock = threading.Lock()
        with closing(connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            # `held`: seconds of ended holds. `since`: when the open hold began, if one is open.
            # `alive`: when the service last recorded it was running. All are on the base decision
            # clock. A database from before holds starts with none.
            db.execute("""
                CREATE TABLE IF NOT EXISTS window_hold (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    held REAL NOT NULL CHECK (held >= 0),
                    since REAL
                )
            """)
            # A database from before downtime was held has no record of when the service ran:
            # that first start holds nothing for the stop before it.
            if "alive" not in {column[1] for column in db.execute("PRAGMA table_info(window_hold)")}:
                db.execute("ALTER TABLE window_hold ADD COLUMN alive REAL")
            db.execute("INSERT OR IGNORE INTO window_hold (singleton, held) VALUES (1, 0)")
            self.held, since, alive = db.execute("SELECT held, since, alive FROM window_hold").fetchone()
            now = self.base()
            # The service was stopped from when it last recorded it was running, and a hold open
            # then may have gone on. Either is held from its start, written before anything else
            # so a second stop can't lose it. After a reboot the base clock is anchored afresh and
            # may be behind a stored time, so the hold starts no later than now.
            starts = [moment for moment in (since, alive) if moment is not None]
            self.since = min(min(starts), now) if starts else None
            if self.since != since:
                db.execute("UPDATE window_hold SET since = ?", (self.since,))
        # How many of the connection and body slots are full now.
        self.full = 0
        # Once none is full, when the open hold ends: QUIET seconds after the service is back, as if
        # refusals stopped only now.
        self.until = now + QUIET if self.since is not None else None
        self.version = self.saved = 0
        self.alive_at = None

    def alive_due(self):
        with self.lock:
            now = self.base()
        return self.alive_at is None or not self.alive_at <= now < self.alive_at + ALIVE

    def alive(self, *, stopping=False):
        """Records, every ALIVE seconds or when the service stops, that it is running now, so a
        later start holds only the time it was stopped. Raises sqlite3.Error."""
        # Look for a pause first, and write any hold before this record, or a crash could lose it.
        self.tick()
        if self.unsaved() or not stopping and not self.alive_due():
            return
        now = self.base()
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("UPDATE window_hold SET alive = ?", (now,))
        self.alive_at = now

    def clock(self):
        """The base clock without held time: it stands still while a hold is open."""
        with self.lock:
            now = self.base()
            self.observe(now)
            return now - self.held - self.open_seconds(now)

    def tick(self):
        """The service's loop calls this every turn, so a running service is seen running."""
        with self.lock:
            self.observe(self.base())

    def observe(self, now):
        """Holds a stretch of more than GAP seconds since the service was last seen running."""
        ran = self.running()
        gap, self.ran = ran - self.ran, ran
        if gap <= GAP:
            return
        start = now - gap
        self.end_if_over(start)
        if self.since is None:
            self.since = start
            self.version += 1
        if not self.full:
            self.until = now + QUIET if self.until is None else max(self.until, now + QUIET)

    def open_seconds(self, now):
        if self.since is None:
            return 0
        return max(0, (now if self.full else min(now, self.until)) - self.since)

    def end_if_over(self, now):
        if self.since is not None and not self.full and now >= self.until:
            self.held += max(0, self.until - self.since)
            self.since = self.until = None
            self.version += 1

    def refusing(self, full):
        """One kind of slot just filled, so the next request of that kind is refused, or has room
        again. Changes memory only: the service's loop writes it within moments with `settle`."""
        with self.lock:
            now = self.base()
            self.observe(now)
            self.end_if_over(now)
            if full:
                self.full += 1
                if self.since is None:
                    self.since = now
                    self.version += 1
            else:
                self.full -= 1
                if not self.full:
                    self.until = now + QUIET

    def unsaved(self):
        with self.lock:
            return self.saved != self.version or (
                self.since is not None and not self.full and self.base() >= self.until)

    def settle(self):
        """Ends a hold whose quiet time has passed and writes any change. Raises sqlite3.Error
        when it can't, so nothing times out on a hold the database doesn't have."""
        with self.lock:
            now = self.base()
            self.observe(now)
            self.end_if_over(now)
            if self.saved == self.version:
                return
        with closing(self.connect()) as db:
            with db:
                db.execute("BEGIN IMMEDIATE")
                # Read under the database's write lock, so writes land in the order they were read.
                with self.lock:
                    version, held, since = self.version, self.held, self.since
                db.execute("UPDATE window_hold SET held = ?, since = ?", (held, since))
            with self.lock:
                self.saved = max(self.saved, version)


class Decisions:
    def __init__(self, connect, mail, clock):
        self.connect = connect
        self.mail = mail
        with closing(connect()) as db:
            db.executescript("""
                BEGIN IMMEDIATE;
                CREATE TABLE IF NOT EXISTS requests (
                    id TEXT PRIMARY KEY,
                    domain TEXT NOT NULL,
                    deadline REAL,
                    outcome TEXT NOT NULL CHECK (outcome IN ('pending', 'approved', 'denied', 'timed_out'))
                );
                -- An empty email is a removal: the partner leaves and nobody is invited in their place.
                CREATE TABLE IF NOT EXISTS partner_changes (
                    request_id TEXT PRIMARY KEY REFERENCES requests(id),
                    role TEXT NOT NULL CHECK (role IN ('primary', 'backup')),
                    revision INTEGER NOT NULL,
                    current TEXT NOT NULL,
                    email TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS decision_recipients (
                    request_id TEXT NOT NULL REFERENCES requests(id),
                    role TEXT NOT NULL CHECK (role IN ('primary', 'backup')),
                    email TEXT NOT NULL,
                    token_hash BLOB UNIQUE,
                    PRIMARY KEY (request_id, role)
                );
                CREATE TABLE IF NOT EXISTS decision_mail (
                    request_id TEXT NOT NULL REFERENCES requests(id),
                    role TEXT NOT NULL,
                    expired INTEGER NOT NULL CHECK (expired IN (0, 1)),
                    message BLOB NOT NULL,
                    PRIMARY KEY (request_id, role, expired)
                );
                CREATE TABLE IF NOT EXISTS decision_clock (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    boot TEXT NOT NULL,
                    epoch REAL NOT NULL,
                    anchor REAL NOT NULL
                );
            """)
            # Requests from before partner changes are all site removals.
            if "kind" not in {column[1] for column in db.execute("PRAGMA table_info(requests)")}:
                db.execute("""
                    ALTER TABLE requests ADD COLUMN kind TEXT NOT NULL DEFAULT 'site-removal'
                    CHECK (kind IN ('site-removal', 'partner-change'))
                """)
            db.execute("COMMIT")
        # Windows run on the decision clock with held time taken out. `base_clock` keeps counting.
        self.base_clock = clock if clock is not None else trusted_clock(connect)
        self.hold = Hold(connect, self.base_clock)
        self.clock = self.hold.clock
        with closing(connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            if "accepted_at" not in {column[1] for column in db.execute("PRAGMA table_info(decision_recipients)")}:
                # When the mail server accepted this partner's decision email, on the decision clock.
                db.execute("ALTER TABLE decision_recipients ADD COLUMN accepted_at REAL")
                self.restart_windows(db)

    def submit(self, request_id, domain, origin):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            saved = db.execute("SELECT domain, kind FROM requests WHERE id = ?", (request_id,)).fetchone()
            if saved is not None:
                return saved == (domain, "site-removal")
            self.open(db, request_id, "site-removal", domain, lambda address, token: message(
                address, "Clearpath site removal request",
                f"Clearpath received a request to unblock {domain}.\n"
                "The selected block covers the domain and its subdomains.\n"
                "Open the link to confirm your decision within seven days. "
                "If nobody responds, Clearpath will apply the request.",
                f"{origin}/decision#{token}", COPY["pages"]["siteRemoval"]))
        return True

    def restart_windows(self, db):
        """Upgrades requests from when a window started as its email reached the outbox.

        That outbox entry shows nothing about acceptance, so every open request with a partner
        starts again: an email no longer in the outbox counts as accepted now, and one still there
        waits to be sent. A request with no partner keeps its deadline.
        """
        now = self.clock()
        for request_id, role in db.execute(f"""
            SELECT request_id, role FROM decision_recipients WHERE request_id IN ({PENDING})
        """).fetchall():
            if not (self.mail / request_id / (role + ".eml")).exists() and not db.execute(
                "SELECT 1 FROM decision_mail WHERE request_id = ? AND role = ? AND expired = 0", (request_id, role)
            ).fetchone():
                db.execute("UPDATE decision_recipients SET accepted_at = ? WHERE request_id = ? AND role = ?",
                           (now, request_id, role))
        db.execute(f"""
            UPDATE requests SET deadline = NULL
            WHERE id IN ({PENDING}) AND id IN (SELECT request_id FROM decision_recipients)
        """)
        self.start_windows(db, now)

    @staticmethod
    def start_windows(db, now):
        """A window starts once the mail server has accepted every remaining partner's email.

        A partner whose email was accepted can decide before then. Until the last one is accepted
        nothing can time out, so an email the server never took can't let a request apply.
        """
        db.execute(f"""
            UPDATE requests SET deadline = ? WHERE id IN ({PENDING}) AND deadline IS NULL
                AND NOT EXISTS (SELECT 1 FROM decision_recipients
                                WHERE request_id = requests.id AND accepted_at IS NULL)
        """, (now + LIFETIME,))

    def open(self, db, request_id, kind, domain, compose):
        partners = db.execute(
            "SELECT role, email FROM invites WHERE token_hash IS NULL AND expires_at IS NULL"
        ).fetchall()
        deadline = None if partners else self.clock() + LIFETIME
        db.execute("INSERT INTO requests VALUES (?, ?, ?, 'pending', ?)",
                   (request_id, domain, deadline, kind))
        for role, address in partners:
            token = secrets.token_urlsafe(32)
            db.execute("INSERT INTO decision_recipients (request_id, role, email, token_hash) VALUES (?, ?, ?, ?)",
                       (request_id, role, address, digest(token)))
            self.queue_mail(db, request_id, role, 0, compose(address, token))

    def change_partner(self, role, email, revision, origin):
        """Ask the accepted partners to approve replacing an accepted partner, or removing them when
        `email` is REMOVAL."""
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            # An accepted partner, or an invitation an earlier change approved.
            current = db.execute(
                "SELECT email FROM invites WHERE role = ? AND revision = ? AND (token_hash IS NULL OR approved)",
                (role, revision),
            ).fetchone()
            if current is None or self.change_open(db):
                return False
            if email != REMOVAL and held_by_other(db, role, email):
                raise SamePartner
            request_id = str(uuid4())
            if email == REMOVAL:
                copy, page = COPY["removal"], "partner-removal"
                text = copy["request"].format(role=role, current=current[0])
            else:
                copy, page = COPY["change"], "partner-change"
                text = copy["request"].format(role=role, current=current[0], email=email)
            # The accepted partners decide. With none, the request waits seven days.
            self.open(db, request_id, "partner-change", "", lambda address, token: message(
                address, copy["subject"], text, f"{origin}/{page}#{token}", copy["page"]))
            db.execute("INSERT INTO partner_changes VALUES (?, ?, ?, ?, ?)",
                       (request_id, role, revision, current[0], email))
        return True

    @staticmethod
    def change_open(db):
        return db.execute(f"SELECT 1 FROM partner_changes WHERE request_id IN ({PENDING})").fetchone() is not None

    @staticmethod
    def changes(db):
        """The latest partner change or removal per role that has not been applied."""
        return {role: {"remove": True, "outcome": outcome} if email == REMOVAL else
                {"email": email, "outcome": outcome} for role, email, outcome in db.execute("""
            SELECT role, email, outcome FROM partner_changes JOIN requests ON id = request_id
            WHERE partner_changes.rowid IN (SELECT MAX(rowid) FROM partner_changes GROUP BY role)
                AND outcome IN ('pending', 'denied')
        """)}

    def status(self, request_id):
        with closing(self.connect()) as db:
            row = db.execute(
                "SELECT domain, outcome FROM requests WHERE id = ? AND kind = 'site-removal'", (request_id,)
            ).fetchone()
            return {"id": request_id, "domain": row[0], "outcome": row[1]} if row else None

    def preview(self, token):
        with closing(self.connect()) as db:
            row = db.execute("""
                SELECT domain, change.role, change.current, change.email FROM requests
                JOIN decision_recipients AS recipient ON id = recipient.request_id
                LEFT JOIN partner_changes AS change ON id = change.request_id
                WHERE token_hash = ? AND outcome = 'pending' AND (deadline IS NULL OR deadline > ?)
            """, (digest(token), self.clock())).fetchone()
            if row is None:
                return None
            if row[1] is None:
                return {"domain": row[0]}
            if row[3] == REMOVAL:
                return {"role": row[1], "current": row[2]}
            return {"role": row[1], "current": row[2], "email": row[3]}

    def decide(self, token, outcome, origin):
        """Records the first answer to a request. Returns what kind of request it was
        ("site-removal", "partner-change" or "partner-removal"), or None when the link no longer
        works."""
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("""
                SELECT id, kind FROM requests JOIN decision_recipients ON id = request_id
                WHERE token_hash = ? AND outcome = 'pending' AND (deadline IS NULL OR deadline > ?)
            """, (digest(token), self.clock())).fetchone()
            if row is None:
                return None
            kind = row[1]
            if kind == "partner-change" and db.execute(
                    "SELECT email FROM partner_changes WHERE request_id = ?", (row[0],)).fetchone()[0] == REMOVAL:
                kind = "partner-removal"
            self.resolve(db, row[0], outcome)
            applied = row[1] == "partner-change" and outcome == "approved"
            if applied:
                self.apply_change(db, row[0], origin, timed_out=False)
        if applied:
            try:
                self.deliver()
            except (OSError, sqlite3.Error):
                pass  # The decision is committed. The service loop retries the durable outbox.
        return kind

    @staticmethod
    def close_open(db):
        """Clearpath was uninstalled, so every open removal request and partner change closes as
        denied: its links stop working, nothing times out or applies, and no partner is replaced.
        A request email not yet written to the outbox is dropped, so it can't follow the notice."""
        for (request_id,) in db.execute(PENDING).fetchall():
            Decisions.resolve(db, request_id, "denied")
            db.execute("DELETE FROM decision_mail WHERE request_id = ? AND expired = 0", (request_id,))

    @staticmethod
    def resolve(db, request_id, outcome):
        db.execute("UPDATE requests SET outcome = ? WHERE id = ?", (outcome, request_id))
        db.execute("UPDATE decision_recipients SET token_hash = NULL WHERE request_id = ?", (request_id,))

    def apply_change(self, db, request_id, origin, *, timed_out):
        role, current, email = db.execute(
            "SELECT role, current, email FROM partner_changes WHERE request_id = ?", (request_id,)
        ).fetchone()
        removal = email == REMOVAL
        token = secrets.token_urlsafe(32)
        # The slot may have been resent to, or accepted by, the same person meanwhile.
        if removal:
            # The slot empties and keeps its revision for the next invitation. Its invitation
            # link, if any, goes with the row.
            db.execute("""
                INSERT INTO emptied_slots (role, revision)
                SELECT role, revision FROM invites WHERE role = ? AND email = ? AND (token_hash IS NULL OR approved)
                ON CONFLICT (role) DO UPDATE SET revision = excluded.revision
            """, (role, current))
            changed = db.execute("""
                DELETE FROM invites WHERE role = ? AND email = ? AND (token_hash IS NULL OR approved)
            """, (role, current))
        else:
            changed = db.execute("""
                UPDATE invites SET email = ?, revision = revision + 1, token_hash = ?, expires_at = ?, approved = 1
                WHERE role = ? AND email = ? AND (token_hash IS NULL OR approved)
            """, (email, digest(token), int(time.time()) + LIFETIME, role, current))
        if changed.rowcount != 1:
            # Unreachable: only an applied change alters the address of an accepted or approved slot,
            # and one change is open at a time. Failing here rolls back the whole pass, which
            # also holds site-removal timeouts, so the guard fails closed.
            raise sqlite3.IntegrityError("The partner changed while the request was open.")
        # The replaced or removed partner loses every open link and stops receiving request mail.
        db.execute(f"DELETE FROM decision_mail WHERE expired = 0 AND role = ? AND request_id IN ({PENDING})",
                   (role,))
        db.execute(f"DELETE FROM decision_recipients WHERE role = ? AND email = ? AND request_id IN ({PENDING})",
                   (role, current))
        # A request left waiting only on that partner's email starts its window now.
        self.start_windows(db, self.clock())
        if removal:
            copy = COPY["removal"]
            self.queue_mail(db, request_id, "removed-partner", 1, message(
                current, copy["appliedSubject"], copy["removed"].format(role=role)))
            other = copy["timedOut"].format(role=role, current=current)
        else:
            copy = COPY["change"]
            self.queue_mail(db, request_id, "new-partner", 1,
                            invitation(role, email, f"{origin}/invite/{role}#{token}"))
            self.queue_mail(db, request_id, "replaced-partner", 1, message(
                current, copy["appliedSubject"], copy["replaced"].format(role=role, email=email)))
            other = copy["timedOut"].format(role=role, email=email)
        if timed_out:
            for (address,) in db.execute(
                "SELECT email FROM decision_recipients WHERE request_id = ? AND role != ?", (request_id, role)
            ).fetchall():
                self.queue_mail(db, request_id, "other-partner", 1, message(
                    address, copy["appliedSubject"], other))

    def advance(self, origin):
        self.hold.settle()
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            for request_id, domain, kind in db.execute(
                "SELECT id, domain, kind FROM requests WHERE outcome = 'pending' AND deadline <= ? "
                "ORDER BY deadline, rowid", (self.clock(),),
            ).fetchall():
                self.resolve(db, request_id, "timed_out")
                if kind == "partner-change":
                    self.apply_change(db, request_id, origin, timed_out=True)
                    continue
                for role, address in db.execute(
                    "SELECT role, email FROM decision_recipients WHERE request_id = ?", (request_id,)
                ).fetchall():
                    self.queue_mail(db, request_id, role, 1, message(
                        address, "Clearpath site removal deadline passed",
                        f"Seven days passed without a decision on the request to unblock {domain}. "
                        "Clearpath can now apply the request."))
        self.deliver()

    @staticmethod
    def recipient(db, request_id, role, address):
        """Whether this address still receives this request's decision link."""
        return db.execute("SELECT 1 FROM decision_recipients WHERE request_id = ? AND role = ? AND email = ?",
                          (request_id, role, address)).fetchone() is not None

    def accepted(self, request_id, role, address):
        """Records that the mail server accepted a partner's decision email."""
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            now = self.clock()
            db.execute("""
                UPDATE decision_recipients SET accepted_at = ?
                WHERE request_id = ? AND role = ? AND email = ? AND accepted_at IS NULL
            """, (now, request_id, role, address))
            self.start_windows(db, now)

    @staticmethod
    def queue_mail(db, request_id, role, expired, mail):
        db.execute("INSERT INTO decision_mail VALUES (?, ?, ?, ?)",
                   (request_id, role, expired, mail.as_bytes()))

    def deliver(self):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            for request_id, expired, kind in db.execute("""
                SELECT DISTINCT request_id, expired, kind FROM decision_mail JOIN requests ON id = request_id
            """).fetchall():
                suffix = ("-applied" if kind == "partner-change" else "-expired") if expired else ""
                publish_batch(self.mail / (request_id + suffix), db.execute("""
                    SELECT role, message FROM decision_mail WHERE request_id = ? AND expired = ?
                """, (request_id, expired)))
                db.execute("DELETE FROM decision_mail WHERE request_id = ? AND expired = ?", (request_id, expired))
