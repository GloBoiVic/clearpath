"""Server-side helpers for the deployed partner service. Run by deploy/admin.sh as root.

Secrets come in on standard input and go out only to files closed to everyone but their owner.
Nothing here prints a password, an owner key or partner data.
"""

import argparse
from contextlib import closing
import io
import json
import os
from pathlib import Path, PurePosixPath
import secrets
import sqlite3
import stat
import sys
import tarfile
import tempfile
import urllib.error
import urllib.request

from clearpath.decisions import TOKEN, message as styled_message
from clearpath.mail import ConfigError, address, load_config


GMAIL = {"host": "smtp.gmail.com", "port": 587, "security": "starttls"}
TOP_LEVEL = {"owner-key", "pairing.sqlite3", "mail"}
REQUIRED = {"owner-key", "pairing.sqlite3"}
# A rollback journal a stop left behind. settle rolls back a hot one and deletes it, and SQLite
# ignores one that is left after that, so a backup leaves it out.
JOURNAL = "pairing.sqlite3-journal"
# Far larger than any real state folder: partner records and a week of mail are a few hundred KB.
LARGEST_ARCHIVE = 64 * 1024 * 1024


class Refused(Exception):
    """A fixed, safe description of why an operation stopped."""


def write_private(path, data):
    """Replace path with data, readable and writable by its owner only, without a partial file."""
    path = Path(path)
    descriptor, temporary = tempfile.mkstemp(prefix=".tmp-", dir=path.parent)
    try:
        os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise


def smtp_config(path, stream):
    """Write a Gmail SMTP configuration from two lines on stream: the address, then the app password."""
    lines = stream.read(4096).split("\n")
    if len(lines) < 2:
        raise Refused("Enter the Gmail address and the app password.")
    sender = lines[0].strip().lower()
    # Google shows app passwords in groups of four letters separated by spaces.
    password = "".join(lines[1].split())
    if address(sender) != sender or not sender.endswith("@gmail.com"):
        raise Refused("That isn't a Gmail address.")
    if len(password) != 16 or not password.isascii() or not password.isalpha():
        raise Refused("An app password is 16 letters. Copy it again from your Google Account.")
    config = dict(GMAIL, username=sender, password=password)
    config["from"] = sender
    data = json.dumps(config).encode("ascii")
    path = Path(path)
    write_private(path, data)
    try:
        load_config(path)
    except ConfigError:
        path.unlink(missing_ok=True)
        raise Refused("The service would not accept that configuration.") from None


def new_owner_key(state):
    """Replace the owner key in a stopped service's state folder. The old key stops working.

    Run as the service user, so nothing here acts as root inside the folder that user controls.
    """
    key = Path(state) / "owner-key"
    if not stat.S_ISREG(key.lstat().st_mode):
        raise Refused("The state folder has no owner key to replace.")
    write_private(key, secrets.token_urlsafe(32).encode("ascii"))


def settle(state):
    """Open the database as the service would, so SQLite rolls back a transaction a stop cut short.

    Run as the service user while the service is stopped, before archive.
    """
    database = (Path(state) / "pairing.sqlite3").absolute().as_uri() + "?mode=rw"
    with closing(sqlite3.connect(database, uri=True)) as db:
        db.execute("SELECT count(*) FROM sqlite_master").fetchone()


def archive(state, destination):
    """Write the state folder of a stopped service to a private .tar.gz at destination."""
    state = Path(state)
    names = {entry.name for entry in state.iterdir()} - {JOURNAL}
    if not REQUIRED <= names:
        raise Refused("The state folder has no owner key or database to back up.")
    # Back up only what restore accepts, so a backup that couldn't be restored fails now, not later.
    if not names <= TOP_LEVEL:
        raise Refused("The state folder holds an unexpected file, so no backup was made.")
    descriptor, temporary = tempfile.mkstemp(prefix=".tmp-", dir=Path(destination).parent)
    try:
        os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "wb") as raw, \
                tarfile.open(fileobj=raw, mode="w:gz", format=tarfile.PAX_FORMAT) as tar:
            for root, directories, files in os.walk(state):
                directories.sort()
                for name in sorted(directories) + sorted(files):
                    path = Path(root, name)
                    if path.parent == state and name == JOURNAL:
                        continue
                    info = path.lstat()
                    if not safe_name(path.relative_to(state).as_posix()):
                        raise Refused("The state folder holds an unexpected file, so no backup was made.")
                    if not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)):
                        raise Refused("The state folder holds something other than files and folders.")
                    member = tar.gettarinfo(str(path), arcname=path.relative_to(state).as_posix())
                    member.uid = member.gid = 0
                    member.uname = member.gname = ""
                    if member.isfile():
                        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
                        with os.fdopen(descriptor, "rb") as content:
                            tar.addfile(member, content)
                    else:
                        tar.addfile(member)
            raw.flush()
            os.fsync(raw.fileno())
        os.replace(temporary, destination)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise


def safe_name(name):
    path = PurePosixPath(name)
    parts = path.parts
    return (bool(parts) and not path.is_absolute() and ".." not in parts and "." not in parts
            and parts[0] in TOP_LEVEL and (len(parts) == 1 or parts[0] == "mail")
            and all(part and "\\" not in part and "\0" not in part for part in parts))


def restore(source, state, uid, gid):
    """Unpack a backup into a new state folder owned by uid:gid. The folder must not exist yet."""
    state = Path(state)
    if Path(source).stat().st_size > LARGEST_ARCHIVE:
        raise Refused("That file is too large to be a Clearpath backup.")
    try:
        tar = tarfile.open(source, mode="r:gz")
    except (OSError, tarfile.TarError, EOFError):
        raise Refused("That file isn't a Clearpath backup.") from None
    with tar:
        try:
            members = tar.getmembers()
        except (OSError, tarfile.TarError, EOFError):
            raise Refused("That file isn't a Clearpath backup.") from None
        names = [member.name for member in members]
        if (len(set(names)) != len(names)
                or not all(safe_name(member.name) and (member.isfile() or member.isdir()) for member in members)
                or not all(member.isdir() == (member.name == "mail") for member in members
                           if "/" not in member.name)
                or not REQUIRED <= {member.name for member in members if member.isfile()}):
            raise Refused("That file isn't a Clearpath backup.")
        if sum(member.size for member in members) > LARGEST_ARCHIVE:
            raise Refused("That file is too large to be a Clearpath backup.")
        key = tar.extractfile("owner-key").read(64).decode("ascii", "replace")
        if not TOKEN.fullmatch(key):
            raise Refused("The backup's owner key isn't valid.")
        state.mkdir(mode=0o700)
        try:
            folders = []
            for member in sorted(members, key=lambda member: member.name.count("/")):
                path = state / member.name
                if member.isdir():
                    path.mkdir(mode=0o700, parents=True, exist_ok=True)
                    folders.append((path, member.mtime))
                else:
                    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
                    with os.fdopen(descriptor, "wb") as stream:
                        stream.write(tar.extractfile(member).read())
                    # The outbox sends oldest first by modification time.
                    os.utime(path, (member.mtime, member.mtime))
            database = (state / "pairing.sqlite3").absolute().as_uri() + "?mode=ro"
            try:
                with closing(sqlite3.connect(database, uri=True)) as db:
                    healthy = db.execute("PRAGMA quick_check").fetchone() == ("ok",)
                    # The tables the service reads first, as Pairing does when it starts.
                    db.execute("SELECT role, email, revision FROM invites LIMIT 0").fetchall()
            except sqlite3.Error:
                healthy = False
            if not healthy:
                raise Refused("The backup's database is damaged.")
            # Last, deepest first, since adding a file changes its folder's time.
            for path, mtime in sorted(folders, key=lambda item: -len(item[0].parts)):
                os.utime(path, (mtime, mtime))
            # The folder stays root's until everything in it is checked and in place.
            for root, directories, files in os.walk(state):
                for name in directories + files:
                    os.chown(os.path.join(root, name), uid, gid)
            os.chown(state, uid, gid)
        except BaseException:
            remove_tree(state)
            raise


def remove_tree(path):
    for root, directories, files in os.walk(path, topdown=False):
        for name in files:
            os.unlink(os.path.join(root, name))
        for name in directories:
            os.rmdir(os.path.join(root, name))
    os.rmdir(path)


def test_email(state, recipient):
    """Queue one test message in the outbox, styled like the partner emails, so it shows how they
    look in a real inbox. The running service sends it like any other.

    Run as the service user, so the file is the service's own and root never acts in its folder.
    """
    if address(recipient) != recipient:
        raise Refused("That isn't an email address the service would send to.")
    message = styled_message(recipient, "Clearpath test email",
                             "Your Clearpath partner service can send email. You can delete this message.")
    outbox = Path(state) / "mail"
    name = "test-" + secrets.token_hex(8)
    # Written under another name first, so the sender never sees half a message.
    draft = outbox / (name + ".draft")
    descriptor = os.open(draft, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "wb") as stream:
        stream.write(bytes(message))
    os.replace(draft, outbox / (name + ".eml"))


def mail_status(state, origin, port=8765):
    """Ask the running service how its email is doing: sending, failing or off."""
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        key = (Path(state) / "owner-key").read_text(encoding="ascii")
        request = urllib.request.Request(
            f"http://127.0.0.1:{port}/mail",
            headers={"Host": origin.split("://", 1)[1], "Authorization": "Bearer " + key},
        )
        with opener.open(request, timeout=5) as response:
            return json.loads(response.read(1024)).get("status", "unknown")
    except (OSError, ValueError, urllib.error.URLError):
        return "not answering"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    command = commands.add_parser("smtp-config")
    command.add_argument("path", type=Path)
    command = commands.add_parser("new-owner-key")
    command.add_argument("state", type=Path)
    command = commands.add_parser("archive")
    command.add_argument("state", type=Path)
    command.add_argument("destination", type=Path)
    command = commands.add_parser("restore")
    command.add_argument("source", type=Path)
    command.add_argument("state", type=Path)
    command.add_argument("--uid", type=int, required=True)
    command.add_argument("--gid", type=int, required=True)
    command = commands.add_parser("test-email")
    command.add_argument("state", type=Path)
    command.add_argument("recipient")
    command = commands.add_parser("settle")
    command.add_argument("state", type=Path)
    command = commands.add_parser("mail-status")
    command.add_argument("state", type=Path)
    command.add_argument("origin")
    command.add_argument("--port", type=int, default=8765)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        if args.command == "smtp-config":
            smtp_config(args.path, io.TextIOWrapper(sys.stdin.buffer, encoding="utf-8", errors="replace"))
        elif args.command == "new-owner-key":
            new_owner_key(args.state)
        elif args.command == "archive":
            archive(args.state, args.destination)
        elif args.command == "restore":
            restore(args.source, args.state, args.uid, args.gid)
        elif args.command == "test-email":
            test_email(args.state, args.recipient)
        elif args.command == "settle":
            settle(args.state)
        else:
            print(mail_status(args.state, args.origin, args.port))
    except Refused as reason:
        print(reason, file=sys.stderr)
        return 1
    except (OSError, sqlite3.Error, tarfile.TarError, EOFError):
        print(f"Could not finish {args.command}.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
