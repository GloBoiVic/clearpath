"""Status-only check-ins, the partner alerts they drive, the weekly note, and the quit, reopening,
unexpected-stop and uninstall notices.

A check-in says that Clearpath is running, by arriving, and whether protection is complete. It can
also say that Clearpath stopped before this without telling the service.
"""

from contextlib import closing
from math import ceil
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
    "reopened": ("reopened", "body"),
    "stopped": ("stopped", "body"),
    "quit-reopened": ("quitReopened", "body"),
    "repeated": ("repeated", "body"),
}
MINUTE = 60
HOUR = 60 * MINUTE
DAY = 24 * HOUR
# How long a quit waits for Clearpath to open again by itself before the partners hear of it.
QUIT_HOLD = 2 * MINUTE


def duration(seconds):
    """How long Clearpath was off, in words, to the nearest minute, or hour from a day on."""
    def count(number, unit):
        return f"{number} {unit}" + ("" if number == 1 else "s")

    minutes = int(seconds / MINUTE + 0.5)  # Half a minute rounds up, unlike round().
    if minutes == 0:
        return "less than a minute"
    if minutes < 60:
        return count(minutes, "minute")
    if minutes < 24 * 60:
        hours, rest = divmod(minutes, 60)
        return count(hours, "hour") + (f" and {count(rest, 'minute')}" if rest else "")
    days, rest = divmod(int(seconds / HOUR + 0.5), 24)
    return count(days, "day") + (f" and {count(rest, 'hour')}" if rest else "")


def at_most(seconds):
    """The longest Clearpath can have been off, in words. Rounded up, so it is never too short."""
    unit = HOUR if seconds > DAY else MINUTE
    return duration(max(1, ceil(seconds / unit)) * unit)


def quick(seconds):
    """How soon Clearpath opened again by itself, in words, to the second."""
    seconds = max(1, int(seconds + 0.5))
    return f"{seconds} second" + ("" if seconds == 1 else "s")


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
            # Who the open quit's email went to, so only they hear that Clearpath opened again. A
            # service updated while a quit was open sends that email to the partners accepted now.
            quit_known = db.execute(
                "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'check_in_quit'").fetchone()
            db.execute("CREATE TABLE IF NOT EXISTS check_in_quit (email TEXT PRIMARY KEY)")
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
                # The last unexpected stop a check-in reported, so one reported again, for example
                # because the answer was lost, isn't told twice.
                "stop_reported": "TEXT",
                # Whether the partners were told of the open quit. One from before quits were held was.
                "quit_told": "INTEGER NOT NULL DEFAULT 1 CHECK (quit_told IN (0, 1))",
                # When the partners last got an email about Clearpath stopping and opening again. The
                # ones in the hour after it are counted, with how long they were off in all.
                "interruption_told": "REAL",
                "interruptions": "INTEGER NOT NULL DEFAULT 0",
                "interrupted_for": "REAL NOT NULL DEFAULT 0",
            })
            self.add_columns(db, "check_in_mail", {
                "kind": self.KIND,
                # For a reopening or unexpected-stop email: seconds since the quit or the last
                # check-in. For a reopening email: whether the check-in that reported it was complete.
                "off_for": "REAL",
                "complete": "INTEGER CHECK (complete IN (0, 1))",
                # For an email about repeated stops: how many.
                "times": "INTEGER",
            })
            self.allow_every_kind(db)
            db.execute("INSERT OR IGNORE INTO check_in (singleton, revision) VALUES (1, ?)", (str(uuid4()),))
            if not quit_known:
                db.execute("""
                    INSERT INTO check_in_quit SELECT DISTINCT email FROM invites WHERE token_hash IS NULL
                    AND EXISTS (SELECT 1 FROM check_in WHERE quit_at IS NOT NULL AND uninstalled_at IS NULL)
                """)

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
                off_for REAL,
                complete INTEGER CHECK (complete IN (0, 1)),
                times INTEGER,
                PRIMARY KEY (window, role)
            )
        """)
        db.execute("""
            INSERT INTO check_in_mail (window, role, email, kind, off_for, complete, times)
            SELECT window, role, email, kind, off_for, complete, times FROM check_in_mail_before
        """)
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

    def receive(self, revision, complete, stopped=None):
        """`stopped` is the id of a run of Clearpath that ended without telling the service. Returns
        False when it wasn't recorded because the check-in was superseded, so the app keeps it."""
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            current, reported = db.execute("SELECT revision, stop_reported FROM check_in").fetchone()
            if current != revision:
                return stopped in (None, reported)  # A repeated or superseded check-in cannot reset the clock.
            now = self.clock()
            # A recovering Mac can reach us before the next scheduled sweep.
            self.queue_due(db, now)
            self.queue_quit(db, now)
            if stopped not in (None, reported):
                self.queue_stopped(db, now)
                db.execute("UPDATE check_in SET stop_reported = ?", (stopped,))
            self.queue_reopened(db, now, complete)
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
            return True

    @staticmethod
    def queue(db, kind, window=None):
        """Queues one batch to every accepted partner. Returns whether anyone was queued."""
        return db.execute("""
            INSERT INTO check_in_mail (window, role, email, kind)
            SELECT ?, MIN(role), email, ? FROM invites WHERE token_hash IS NULL GROUP BY email
        """, (window or str(uuid4()), kind)).rowcount > 0

    @staticmethod
    def queue_reopened(db, now, complete):
        """The first check-in after a quit: the partners who got the quit email and are still
        accepted hear how long Clearpath was off and whether protection is on. When it opened again
        before they were told of the quit, one email says both. A check-in after an uninstall
        notice comes from Clearpath installed again, so nobody hears of a reopening."""
        quit_at, told, uninstalled_at = db.execute(
            "SELECT quit_at, quit_told, uninstalled_at FROM check_in").fetchone()
        if quit_at is not None and uninstalled_at is None and not told:
            CheckIns.interrupted(db, now, "quit-reopened", max(0, now - quit_at))
        elif quit_at is not None and uninstalled_at is None:
            db.execute("""
                INSERT INTO check_in_mail (window, role, email, kind, off_for, complete)
                SELECT ?, MIN(role), email, 'reopened', ?, ? FROM invites
                WHERE token_hash IS NULL AND email IN (SELECT email FROM check_in_quit) GROUP BY email
            """, (str(uuid4()), max(0, now - quit_at), int(bool(complete))))
        db.execute("DELETE FROM check_in_quit")

    @staticmethod
    def queue_stopped(db, now):
        """Clearpath stopped without telling the service. The accepted partners hear that it's running
        again and how long it was off at most: since the last check-in, on this service's clock.
        After a quit the partners were told of, the reopening email covers it, and after an uninstall
        notice Clearpath was installed again. Without an earlier check-in, the stop was before pairing."""
        last_received, quit_at, uninstalled_at = db.execute(
            "SELECT last_received, quit_at, uninstalled_at FROM check_in").fetchone()
        if last_received is None or quit_at is not None or uninstalled_at is not None:
            return
        CheckIns.interrupted(db, now, "stopped", max(0, now - last_received))

    @staticmethod
    def interrupted(db, now, kind, off_for):
        """Clearpath stopped or was quit, and is running again. The partners get one email at once.
        Any more in the next hour are counted instead, so Clearpath reopening itself over and over
        doesn't flood them, and one email then says how many and how long it was off in all."""
        CheckIns.queue_repeated(db, now)
        if db.execute("SELECT interruption_told FROM check_in").fetchone()[0] is not None:
            db.execute("""
                UPDATE check_in SET interruptions = interruptions + 1, interrupted_for = interrupted_for + ?
            """, (off_for,))
            return
        # Partners who accepted after a quit aren't told of it.
        heard = "AND email IN (SELECT email FROM check_in_quit)" if kind == "quit-reopened" else ""
        if db.execute(f"""
            INSERT INTO check_in_mail (window, role, email, kind, off_for)
            SELECT ?, MIN(role), email, ?, ? FROM invites WHERE token_hash IS NULL {heard} GROUP BY email
        """, (str(uuid4()), kind, off_for)).rowcount > 0:
            db.execute("UPDATE check_in SET interruption_told = ?", (now,))

    @staticmethod
    def queue_repeated(db, now):
        """An hour after the last email about a stop, one email for those counted since. While they
        go on, the partners hear once an hour."""
        told, times, off_for = db.execute(
            "SELECT interruption_told, interruptions, interrupted_for FROM check_in").fetchone()
        if told is None or now < told + HOUR:
            return
        if times:
            db.execute("""
                INSERT INTO check_in_mail (window, role, email, kind, off_for, times)
                SELECT ?, MIN(role), email, 'repeated', ?, ? FROM invites WHERE token_hash IS NULL GROUP BY email
            """, (str(uuid4()), off_for, times))
        db.execute("UPDATE check_in SET interruption_told = ?, interruptions = 0, interrupted_for = 0",
                   (now if times else None,))

    @staticmethod
    def queue_quit(db, now):
        """Clearpath didn't open again by itself soon after a quit, so the partners hear of the quit."""
        quit_at, told, uninstalled_at = db.execute(
            "SELECT quit_at, quit_told, uninstalled_at FROM check_in").fetchone()
        if quit_at is None or told or uninstalled_at is not None or now < quit_at + QUIT_HOLD:
            return
        db.execute("""
            INSERT INTO check_in_mail (window, role, email, kind)
            SELECT ?, MIN(role), email, 'quit' FROM invites
            WHERE token_hash IS NULL AND email IN (SELECT email FROM check_in_quit) GROUP BY email
        """, (str(uuid4()),))
        db.execute("UPDATE check_in SET quit_told = 1")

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
                incomplete_since = NULL, incomplete_alerted = 0,
                interruption_told = NULL, interruptions = 0, interrupted_for = 0
        """, (self.clock(), str(uuid4())))
        db.execute("DELETE FROM check_in_quit")
        self.queue(db, "uninstalled")
        return True

    def quit(self, db):
        """The user quit Clearpath. Unless a quit is already open or Clearpath was uninstalled,
        the accepted partners hear of it once `QUIT_HOLD` has passed without a check-in. Returns
        whether this notice was the first.

        A check-in before then means Clearpath opened again by itself, and one email says so. A later
        one tells the same partners that Clearpath opened again. Nothing else changes:
        the missed-check-in alert still follows 24 hours after the last check-in.

        A new revision means a check-in that started before the quit can't land after it and tell the
        partners Clearpath is running again while it is quit.
        """
        quit_at, uninstalled_at = db.execute("SELECT quit_at, uninstalled_at FROM check_in").fetchone()
        if quit_at is not None or uninstalled_at is not None:
            return False
        db.execute("UPDATE check_in SET quit_at = ?, quit_told = 0, revision = ?", (self.clock(), str(uuid4())))
        db.execute("DELETE FROM check_in_quit")
        db.execute("INSERT OR IGNORE INTO check_in_quit SELECT DISTINCT email FROM invites WHERE token_hash IS NULL")
        return True

    def advance(self):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            now = self.clock()
            self.queue_due(db, now)
            self.queue_quit(db, now)
            self.queue_repeated(db, now)
            self.queue_weekly(db, now)
        self.deliver()

    def deliver(self):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            for window, kind, off_for, complete, times in db.execute(
                "SELECT DISTINCT window, kind, off_for, complete, times FROM check_in_mail"
            ).fetchall():
                section, body = KINDS[kind]
                copy = COPY[section]
                content = copy[body]
                if kind == "reopened":
                    content = content.format(duration=duration(off_for),
                                             protection=copy["on" if complete else "incomplete"])
                elif kind == "stopped":
                    content = content.format(duration=at_most(off_for))
                elif kind == "quit-reopened":
                    content = content.format(duration=quick(off_for))
                elif kind == "repeated":
                    content = content.format(duration=at_most(off_for),
                                             times="once more" if times == 1 else f"{times} more times")
                # A replaced partner can no longer receive an undelivered alert.
                recipients = db.execute("""
                    SELECT role, email FROM check_in_mail WHERE window = ?
                    AND email IN (SELECT email FROM invites WHERE token_hash IS NULL)
                """, (window,)).fetchall()
                if recipients:
                    publish_batch(self.mail / ("check-in-" + window), (
                        (role, message(email, copy["subject"], content).as_bytes())
                        for role, email in recipients
                    ))
                db.execute("DELETE FROM check_in_mail WHERE window = ?", (window,))
