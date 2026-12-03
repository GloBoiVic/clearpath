"""Status-only check-ins, the partner alerts they drive, the weekly note, and the quit and uninstall notices.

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
    "uninstalled": ("uninstalled", "body"),
    "quit": ("quit", "body"),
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
                # When Leave Clearpath said Clearpath was uninstalled. Until the next check-in, the
                # service expects none and sends no alerts or weekly notes.
                "uninstalled_at": "REAL",
                # When the user last quit Clearpath, if no check-in has arrived since. Until one
                # does, a repeated quit notice emails nobody again.
                "quit_at": "REAL",
            })
            self.add_columns(db, "check_in_mail", {"kind": self.KIND})
            self.allow_every_kind(db)
            db.execute("INSERT OR IGNORE INTO check_in (singleton, revision) VALUES (1, ?)", (str(uuid4()),))

    KIND = "TEXT NOT NULL DEFAULT 'missed' CHECK (kind IN ({}))".format(", ".join(f"'{kind}'" for kind in KINDS))

    @staticmethod
    def allow_every_kind(db):
        """A database from before a kind was added only allows the kinds it knew. SQLite can't
        change a CHECK in place, so the table is copied into one that allows every kind.
        The copy names its columns: a column added to check_in_mail later belongs here too."""
        schema = db.execute("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'check_in_mail'").fetchone()[0]
        if all(f"'{kind}'" in schema for kind in KINDS):
            return
        db.execute("ALTER TABLE check_in_mail RENAME TO check_in_mail_before")
        db.execute(f"""
            CREATE TABLE check_in_mail (
                window TEXT NOT NULL,
                role TEXT NOT NULL CHECK (role IN ('primary', 'backup')),
                email TEXT NOT NULL,
                kind {CheckIns.KIND},
                PRIMARY KEY (window, role)
            )
        """)
        db.execute("INSERT INTO check_in_mail SELECT window, role, email, kind FROM check_in_mail_before")
        db.execute("DROP TABLE check_in_mail_before")

    @staticmethod
    def add_columns(db, table, columns):
        present = {column[1] for column in db.execute(f"PRAGMA table_info({table})")}
        for name, definition in columns.items():
            if name not in present:
                db.execute(f"ALTER TABLE {table} ADD COLUMN {name} {definition}")

    def revision(self):
        with closing(self.connect()) as db:
            return db.execute("SELECT revision FROM check_in").fetchone()[0]

    def partner_accepted(self, db, role):
        # Give the first accepted partner a full window, including when a
        # previously solo installation already has a last-received time.
        count = db.execute("SELECT COUNT(*) FROM invites WHERE token_hash IS NULL").fetchone()[0]
        if count == 1:
            db.execute("UPDATE check_in SET first_partner_since = ?", (self.clock(),))
        # A partner who accepts after an uninstall notice would otherwise hear nothing at all,
        # since no alert or weekly note follows a notice. They get the notice themselves.
        if db.execute("SELECT uninstalled_at FROM check_in").fetchone()[0] is not None:
            db.execute("""
                INSERT INTO check_in_mail (window, role, email, kind)
                SELECT ?, role, email, 'uninstalled' FROM invites WHERE role = ? AND token_hash IS NULL
            """, (str(uuid4()), role))

    def receive(self, revision, complete):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            if db.execute("SELECT revision FROM check_in").fetchone()[0] != revision:
                return  # A repeated or superseded check-in cannot reset the clock.
            now = self.clock()
            # A recovering Mac can reach us before the next scheduled sweep.
            self.queue_due(db, now)
            # A check-in after an uninstall notice means Clearpath runs and is paired again, so the
            # service expects check-ins again from now on, and the weekly note's week starts again.
            db.execute("""
                UPDATE check_in SET week_started = CASE WHEN uninstalled_at IS NULL THEN week_started ELSE ? END
            """, (now,))
            db.execute("""
                UPDATE check_in SET revision = ?, last_received = ?, alerted = 0, uninstalled_at = NULL,
                    quit_at = NULL
            """, (str(uuid4()), now))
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
        revision, last_received, first_partner_since, alerted, uninstalled_at = db.execute(
            "SELECT revision, last_received, first_partner_since, alerted, uninstalled_at FROM check_in"
        ).fetchone()
        if alerted or last_received is None or uninstalled_at is not None:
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
        week_started, last_received, uninstalled_at = db.execute(
            "SELECT week_started, last_received, uninstalled_at FROM check_in"
        ).fetchone()
        if uninstalled_at is not None:
            return
        if week_started is None:
            db.execute("UPDATE check_in SET week_started = ?", (now,))
            return
        if now < week_started + WEEK:
            return
        # After a stopped service, one note covers the last seven days.
        checked_in = last_received is not None and last_received > now - WEEK
        CheckIns.queue(db, "weekly" if checked_in else "weekly-missed")
        db.execute("UPDATE check_in SET week_started = ?", (now,))

    def uninstalled(self, db):
        """Leave Clearpath is removing Clearpath. Emails the accepted partners once and stops
        expecting check-ins until the next one. Returns whether this notice was the first.

        A new revision means a check-in that started before the notice can't land after it and
        start the 24 hours again.
        """
        if db.execute("SELECT uninstalled_at FROM check_in").fetchone()[0] is not None:
            return False
        db.execute("""
            UPDATE check_in SET uninstalled_at = ?, revision = ?, alerted = 0,
                incomplete_since = NULL, incomplete_alerted = 0
        """, (self.clock(), str(uuid4())))
        self.queue(db, "uninstalled")
        return True

    def quit(self, db):
        """The user quit Clearpath. Emails the accepted partners at once, unless a quit since the
        last check-in already did or Clearpath was uninstalled. Returns whether it queued the notice.

        Nothing else changes: the missed-check-in alert still follows 24 hours after the last check-in,
        and no email says Clearpath opened again.
        """
        quit_at, uninstalled_at = db.execute("SELECT quit_at, uninstalled_at FROM check_in").fetchone()
        if quit_at is not None or uninstalled_at is not None:
            return False
        db.execute("UPDATE check_in SET quit_at = ?", (self.clock(),))
        self.queue(db, "quit")
        return True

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
