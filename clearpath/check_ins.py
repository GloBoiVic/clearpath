"""Status-only check-ins, the partner alerts they drive and the weekly note.

A check-in says that Clearpath is running, by arriving, and whether protection is complete.
"""

from contextlib import closing
from uuid import uuid4

from .decisions import COPY, message, publish_batch


WINDOW = 24 * 60 * 60
WEEK = 7 * 24 * 60 * 60
# Each queued batch is one of these, keyed to its copy in partner-copy.json.
KINDS = {
    "missed": ("missedCheckIn", "body"),
    "incomplete": ("incompleteProtection", "body"),
    "weekly": ("weeklyNote", "checkedIn"),
    "weekly-missed": ("weeklyNote", "notCheckedIn"),
}


class CheckIns:
    def __init__(self, connect, mail, clock):
        self.connect = connect
        self.mail = mail
        self.clock = clock
        with closing(connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("""
                CREATE TABLE IF NOT EXISTS check_in (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    revision TEXT NOT NULL,
                    last_received REAL,
                    first_partner_since REAL,
                    alerted INTEGER NOT NULL DEFAULT 0 CHECK (alerted IN (0, 1))
                )
            """)
            db.execute("""
                CREATE TABLE IF NOT EXISTS check_in_mail (
                    window TEXT NOT NULL,
                    role TEXT NOT NULL CHECK (role IN ('primary', 'backup')),
                    email TEXT NOT NULL,
                    PRIMARY KEY (window, role)
                )
            """)
            # Added for protection status and the weekly note. A database from before keeps
            # its queued missed-check-in alerts.
            self.add_columns(db, "check_in", {
                # The first check-in of the current run of incomplete ones, if the latest was incomplete.
                "incomplete_since": "REAL",
                "incomplete_alerted": "INTEGER NOT NULL DEFAULT 0 CHECK (incomplete_alerted IN (0, 1))",
                # When the current week for the weekly note began.
                "week_started": "REAL",
            })
            self.add_columns(db, "check_in_mail", {
                "kind": "TEXT NOT NULL DEFAULT 'missed' CHECK (kind IN ({}))".format(
                    ", ".join(f"'{kind}'" for kind in KINDS)),
            })
            db.execute("INSERT OR IGNORE INTO check_in (singleton, revision) VALUES (1, ?)", (str(uuid4()),))

    @staticmethod
    def add_columns(db, table, columns):
        present = {column[1] for column in db.execute(f"PRAGMA table_info({table})")}
        for name, definition in columns.items():
            if name not in present:
                db.execute(f"ALTER TABLE {table} ADD COLUMN {name} {definition}")

    def revision(self):
        with closing(self.connect()) as db:
            return db.execute("SELECT revision FROM check_in").fetchone()[0]

    def partner_accepted(self, db):
        # Give the first accepted partner a full window, including when a
        # previously solo installation already has a last-received time.
        count = db.execute("SELECT COUNT(*) FROM invites WHERE token_hash IS NULL").fetchone()[0]
        if count == 1:
            db.execute("UPDATE check_in SET first_partner_since = ?", (self.clock(),))

    def receive(self, revision, complete):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            if db.execute("SELECT revision FROM check_in").fetchone()[0] != revision:
                return  # A repeated or superseded check-in cannot reset the clock.
            now = self.clock()
            # A recovering Mac can reach us before the next scheduled sweep.
            self.queue_due(db, now)
            db.execute("UPDATE check_in SET revision = ?, last_received = ?, alerted = 0",
                       (str(uuid4()), now))
            if complete:
                # Complete protection ends the stretch, so the next one can alert again.
                db.execute("UPDATE check_in SET incomplete_since = NULL, incomplete_alerted = 0")
            else:
                self.queue_incomplete(db, now)

    @staticmethod
    def queue(db, kind, window=None):
        """Queues one batch to every accepted partner. Returns whether anyone was queued."""
        return db.execute("""
            INSERT INTO check_in_mail (window, role, email, kind)
            SELECT ?, MIN(role), email, ? FROM invites WHERE token_hash IS NULL GROUP BY email
        """, (window or str(uuid4()), kind)).rowcount > 0

    @staticmethod
    def queue_incomplete(db, now):
        """Alerts once per stretch when every check-in for a full window reported incomplete
        protection. Without a check-in there is no report, and the missed-check-in alert applies."""
        since, alerted, first_partner_since = db.execute(
            "SELECT incomplete_since, incomplete_alerted, first_partner_since FROM check_in"
        ).fetchone()
        if since is None:
            db.execute("UPDATE check_in SET incomplete_since = ?", (now,))
            return
        # Like the missed-check-in alert, the first accepted partner gets a full window.
        start = max(since, first_partner_since) if first_partner_since is not None else since
        if not alerted and now >= start + WINDOW and CheckIns.queue(db, "incomplete"):
            db.execute("UPDATE check_in SET incomplete_alerted = 1")

    @staticmethod
    def queue_due(db, now):
        revision, last_received, first_partner_since, alerted = db.execute(
            "SELECT revision, last_received, first_partner_since, alerted FROM check_in"
        ).fetchone()
        if alerted or last_received is None:
            return
        window_start = max(last_received, first_partner_since) if first_partner_since is not None else last_received
        if now < window_start + WINDOW:
            return
        if CheckIns.queue(db, "missed", revision):
            db.execute("UPDATE check_in SET alerted = 1")

    @staticmethod
    def queue_weekly(db, now):
        """Once a week while a partner is accepted, a note that says whether Clearpath checked in.
        The note stops when the service stops, which is how partners notice."""
        if db.execute("SELECT 1 FROM invites WHERE token_hash IS NULL").fetchone() is None:
            return
        week_started, last_received = db.execute(
            "SELECT week_started, last_received FROM check_in"
        ).fetchone()
        if week_started is None:
            db.execute("UPDATE check_in SET week_started = ?", (now,))
            return
        if now < week_started + WEEK:
            return
        # After a stopped service, one note covers the last seven days.
        checked_in = last_received is not None and last_received > now - WEEK
        CheckIns.queue(db, "weekly" if checked_in else "weekly-missed")
        db.execute("UPDATE check_in SET week_started = ?", (now,))

    def advance(self):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            now = self.clock()
            self.queue_due(db, now)
            self.queue_weekly(db, now)
        self.deliver()

    def deliver(self):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            for window, kind in db.execute("SELECT DISTINCT window, kind FROM check_in_mail").fetchall():
                section, body = KINDS[kind]
                copy = COPY[section]
                # A replaced partner can no longer receive an undelivered alert.
                recipients = db.execute("""
                    SELECT role, email FROM check_in_mail WHERE window = ?
                    AND email IN (SELECT email FROM invites WHERE token_hash IS NULL)
                """, (window,)).fetchall()
                if recipients:
                    publish_batch(self.mail / ("check-in-" + window), (
                        (role, message(email, copy["subject"], copy[body]).as_bytes())
                        for role, email in recipients
                    ))
                db.execute("DELETE FROM check_in_mail WHERE window = ?", (window,))
