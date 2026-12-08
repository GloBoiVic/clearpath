"""The server deployment files: the file list, the scripts' syntax and deploy/ops.py on real temp folders.

Nothing here contacts a mail server, Tailscale or GitHub, and the service runs on loopback only.
"""

import io
import json
import os
from pathlib import Path
import re
import signal
import socket
import sqlite3
import stat
import subprocess
import sys
import tarfile
import tempfile
import unittest

from clearpath import mail
from clearpath.decisions import TOKEN
from clearpath.mail import load_config
from clearpath.partners import Pairing
from deploy import ops
from fixtures.partner_mail import check


ROOT = Path(__file__).resolve().parent.parent
PASSWORD = "abcdefghijklmnop"


def shipped(folder):
    return {path.relative_to(ROOT).as_posix() for path in (ROOT / folder).rglob("*")
            if path.is_file() and "__pycache__" not in path.parts and path.suffix != ".pyc"}


def run_ops(*args, stdin=""):
    return subprocess.run([sys.executable, "-m", "deploy.ops", *args], cwd=ROOT, input=stdin,
                          capture_output=True, text=True, timeout=30)


class TemporaryState(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        os.chmod(self.root, 0o700)


class FileListTests(unittest.TestCase):
    def test_file_list_names_exactly_the_service_and_deploy_files(self):
        listed = [line for line in (ROOT / "deploy/files.txt").read_text().splitlines()
                  if line and not line.startswith("#")]
        self.assertEqual(len(listed), len(set(listed)))
        self.assertEqual(set(listed), shipped("clearpath") | shipped("deploy"))

    def test_installer_accepts_only_plain_paths_from_the_file_list(self):
        pattern = re.compile(r"(clearpath|deploy)/[A-Za-z0-9_.-]+")
        for line in (ROOT / "deploy/files.txt").read_text().splitlines():
            if line and not line.startswith("#"):
                self.assertRegex(line, pattern)
                self.assertFalse(line.split("/")[1].startswith("."))

    def test_shell_scripts_parse(self):
        for script in ("deploy/install.sh", "deploy/admin.sh"):
            result = subprocess.run(["bash", "-n", str(ROOT / script)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_service_unit_passes_the_options_the_service_defines(self):
        unit = (ROOT / "deploy/clearpath.service").read_text()
        start = next(line for line in unit.splitlines() if line.startswith("ExecStart="))
        options = re.findall(r"--[a-z-]+", start)
        self.assertEqual(options, ["--state-dir", "--port", "--public-origin", "--smtp-config"])
        help_text = subprocess.run([sys.executable, "-m", "clearpath.partners", "--help"], cwd=ROOT,
                                   capture_output=True, text=True, timeout=30).stdout
        for option in options:
            self.assertIn(option, help_text)
        self.assertIn("User=clearpath", unit)
        self.assertIn("--smtp-config /etc/clearpath/smtp.json", start)
        self.assertIn("ProtectSystem=strict", unit)


class SmtpConfigTests(TemporaryState):
    def test_writes_a_private_gmail_configuration_the_service_accepts(self):
        path = self.root / "smtp.json"
        # Google shows app passwords in groups of four.
        result = run_ops("smtp-config", str(path), stdin="Clearpath.Test@Gmail.com\nabcd efgh ijkl mnop\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        config = load_config(path)
        self.assertEqual((config.host, config.port, config.security), ("smtp.gmail.com", 587, "starttls"))
        self.assertEqual((config.username, config.sender), ("clearpath.test@gmail.com",) * 2)
        self.assertEqual(config.password, PASSWORD)
        self.assertNotIn("abcd", result.stdout + result.stderr)
        self.assertEqual([entry.name for entry in self.root.iterdir()], ["smtp.json"])

    def test_refuses_bad_input_without_writing_or_echoing_it(self):
        path = self.root / "smtp.json"
        for stdin in ("someone@example.test\n" + PASSWORD + "\n",
                      "not an address\n" + PASSWORD + "\n",
                      "clearpath.test@gmail.com\nshort\n",
                      "clearpath.test@gmail.com\nabcdefghijklmn0p\n",
                      "clearpath.test@gmail.com\n"):
            result = run_ops("smtp-config", str(path), stdin=stdin)
            self.assertEqual(result.returncode, 1)
            self.assertFalse(path.exists())
            secret = stdin.split("\n")[1]
            if secret:
                self.assertNotIn(secret, result.stdout + result.stderr)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_replaces_an_existing_configuration(self):
        path = self.root / "smtp.json"
        ops.smtp_config(path, io.StringIO("first.test@gmail.com\n" + PASSWORD + "\n"))
        ops.smtp_config(path, io.StringIO("second.test@gmail.com\nponmlkjihgfedcba\n"))
        self.assertEqual(load_config(path).username, "second.test@gmail.com")


class StateArchiveTests(TemporaryState):
    def make_state(self):
        state = self.root / "state"
        Pairing(state)
        mail = state / "mail"
        (mail / "invite.eml").write_bytes(b"To: partner@example.test\n\nInvitation\n")
        batch = mail / "batch-1"
        batch.mkdir(mode=0o700)
        (batch / "alert.eml").write_bytes(b"To: partner@example.test\n\nAlert\n")
        os.utime(mail / "invite.eml", (1_700_000_000.25, 1_700_000_000.25))
        os.utime(batch / "alert.eml", (1_700_000_100.5, 1_700_000_100.5))
        os.utime(batch, (1_700_000_200, 1_700_000_200))
        return state

    def test_round_trip_keeps_key_records_outbox_and_order(self):
        state = self.make_state()
        backup = self.root / "backup.tar.gz"
        ops.archive(state, backup)
        self.assertEqual(stat.S_IMODE(backup.stat().st_mode), 0o600)
        restored = self.root / "restored"
        ops.restore(backup, restored, os.getuid(), os.getgid())
        self.assertEqual((restored / "owner-key").read_text(), (state / "owner-key").read_text())
        self.assertEqual(Pairing(restored).owner_key, (state / "owner-key").read_text())
        for name in ("mail/invite.eml", "mail/batch-1/alert.eml"):
            self.assertEqual((restored / name).read_bytes(), (state / name).read_bytes())
            self.assertAlmostEqual((restored / name).stat().st_mtime, (state / name).stat().st_mtime, places=3)
            self.assertEqual(stat.S_IMODE((restored / name).stat().st_mode), 0o600)
        self.assertAlmostEqual((restored / "mail/batch-1").stat().st_mtime, 1_700_000_200, places=3)
        for folder in (restored, restored / "mail", restored / "mail/batch-1"):
            self.assertEqual(stat.S_IMODE(folder.stat().st_mode), 0o700)
        with sqlite3.connect(restored / "pairing.sqlite3") as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(), ("ok",))

    def test_archive_refuses_what_restore_would_refuse(self):
        state = self.make_state()
        for leftover in (state / "pairing.sqlite3-wal", state / "other"):
            with self.subTest(leftover.name):
                leftover.write_bytes(b"x")
                with self.assertRaises(ops.Refused):
                    ops.archive(state, self.root / "backup.tar.gz")
                self.assertFalse((self.root / "backup.tar.gz").exists())
                leftover.unlink()

    def test_settle_then_archive_leaves_out_a_journal_a_stop_left(self):
        state = self.make_state()
        records = (state / "pairing.sqlite3").read_bytes()
        # What a process killed mid-transaction leaves: a journal whose header was never synced.
        (state / "pairing.sqlite3-journal").write_bytes(bytes(512))
        result = run_ops("settle", str(state))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((state / "pairing.sqlite3").read_bytes(), records)
        backup = self.root / "backup.tar.gz"
        ops.archive(state, backup)
        with tarfile.open(backup) as tar:
            self.assertNotIn("pairing.sqlite3-journal", tar.getnames())
        ops.restore(backup, self.root / "restored", os.getuid(), os.getgid())

    def test_archive_refuses_a_link_in_the_state_folder(self):
        state = self.make_state()
        (state / "mail" / "elsewhere").symlink_to(self.root)
        with self.assertRaises(ops.Refused):
            ops.archive(state, self.root / "backup.tar.gz")
        self.assertFalse((self.root / "backup.tar.gz").exists())

    def bad_archive(self, add):
        path = self.root / "bad.tar.gz"
        with tarfile.open(path, "w:gz", format=tarfile.PAX_FORMAT) as tar:
            add(tar)
        return path

    @staticmethod
    def add_file(tar, name, data):
        member = tarfile.TarInfo(name)
        member.size = len(data)
        tar.addfile(member, io.BytesIO(data))

    def test_restore_refuses_anything_but_a_clearpath_backup(self):
        key = b"A" * 43

        def valid(tar):
            self.add_file(tar, "owner-key", key)
            self.add_file(tar, "pairing.sqlite3", b"")

        def link(tar):
            valid(tar)
            member = tarfile.TarInfo("mail")
            member.type = tarfile.SYMTYPE
            member.linkname = "/etc"
            tar.addfile(member)

        cases = {
            "escape": lambda tar: (valid(tar), self.add_file(tar, "mail/../../escape", b"x")),
            "absolute": lambda tar: (valid(tar), self.add_file(tar, "/tmp/escape", b"x")),
            "unknown": lambda tar: (valid(tar), self.add_file(tar, "other", b"x")),
            "link": link,
            "no key": lambda tar: self.add_file(tar, "pairing.sqlite3", b""),
            "bad key": lambda tar: (self.add_file(tar, "owner-key", b"short"),
                                    self.add_file(tar, "pairing.sqlite3", b"")),
            "mail file": lambda tar: (valid(tar), self.add_file(tar, "mail", b"x")),
            "duplicate": lambda tar: (valid(tar), self.add_file(tar, "owner-key", key)),
        }
        for name, add in cases.items():
            with self.subTest(name):
                target = self.root / ("restored-" + name.replace(" ", "-"))
                with self.assertRaises(ops.Refused):
                    ops.restore(self.bad_archive(add), target, os.getuid(), os.getgid())
                self.assertFalse(target.exists())
        self.assertFalse((self.root.parent / "escape").exists())

    def test_restore_refuses_a_damaged_or_empty_database_and_leaves_nothing(self):
        empty = self.root / "empty.sqlite3"
        sqlite3.connect(empty).close()
        for database in (b"SQLite format 3\0" + b"\xff" * 200, empty.read_bytes()):
            def add(tar):
                self.add_file(tar, "owner-key", b"A" * 43)
                self.add_file(tar, "pairing.sqlite3", database)
            target = self.root / "restored"
            with self.assertRaises(ops.Refused):
                ops.restore(self.bad_archive(add), target, os.getuid(), os.getgid())
            self.assertFalse(target.exists())

    def test_restore_refuses_an_archive_that_unpacks_too_large(self):
        def add(tar):
            self.add_file(tar, "owner-key", b"A" * 43)
            self.add_file(tar, "pairing.sqlite3", b"")
            member = tarfile.TarInfo("mail/huge.eml")
            member.size = ops.LARGEST_ARCHIVE
            tar.addfile(member, io.BytesIO(bytes(ops.LARGEST_ARCHIVE)))
        source = self.bad_archive(add)
        self.assertLess(source.stat().st_size, ops.LARGEST_ARCHIVE)
        with self.assertRaises(ops.Refused):
            ops.restore(source, self.root / "restored", os.getuid(), os.getgid())
        self.assertFalse((self.root / "restored").exists())

    def test_restore_refuses_an_existing_folder_and_a_non_archive(self):
        state = self.make_state()
        backup = self.root / "backup.tar.gz"
        ops.archive(state, backup)
        with self.assertRaises(FileExistsError):
            ops.restore(backup, state, os.getuid(), os.getgid())
        junk = self.root / "junk.tar.gz"
        junk.write_bytes(b"not a tar")
        with self.assertRaises(ops.Refused):
            ops.restore(junk, self.root / "restored", os.getuid(), os.getgid())

    def test_new_owner_key_replaces_the_key_privately(self):
        state = self.make_state()
        old = (state / "owner-key").read_text()
        result = run_ops("new-owner-key", str(state))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout + result.stderr, "")
        new = (state / "owner-key").read_text()
        self.assertNotEqual(new, old)
        self.assertRegex(new, TOKEN)
        self.assertEqual(stat.S_IMODE((state / "owner-key").stat().st_mode), 0o600)
        self.assertEqual(Pairing(state).owner_key, new)
        self.assertEqual(sorted(entry.name for entry in state.iterdir()), ["mail", "owner-key", "pairing.sqlite3"])


class TestEmailTests(TemporaryState):
    def test_queues_one_message_the_sender_would_send_and_its_gate_allows(self):
        state = self.root / "state"
        pairing = Pairing(state)
        result = run_ops("test-email", str(state), "owner@example.test")
        self.assertEqual(result.returncode, 0, result.stderr)
        queued = mail.queued(state / "mail")
        self.assertEqual(len(queued), 1)
        path = queued[0][1]
        self.assertRegex(path.name, r"^test-[0-9a-f]{16}\.eml$")
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        # Written by whoever runs it (the service user on the server), never handed over by chown.
        self.assertEqual(path.stat().st_uid, os.getuid())
        config = mail.Config("smtp.example.test", 587, "starttls", "sender@example.test", "sender@example.test", "x")
        message, recipient = mail.Sender(config, state / "mail").envelope(path)
        self.assertEqual(recipient, "owner@example.test")
        self.assertEqual(message["Subject"], "Clearpath test email")
        # Styled like the partner emails, so it shows how they look in a real inbox.
        check(message)
        self.assertTrue(pairing.wanted(path, recipient))
        self.assertEqual(sorted(entry.name for entry in (state / "mail").iterdir()), [path.name])

    def test_refuses_an_address_the_service_would_not_send_to(self):
        state = self.root / "state"
        Pairing(state)
        for recipient in ("not an address", "Name <owner@example.test>", "owner@localhost"):
            with self.assertRaises(ops.Refused):
                ops.test_email(state, recipient)
        self.assertEqual(list((state / "mail").iterdir()), [])


class MailStatusTests(TemporaryState):
    def test_reads_the_running_services_mail_status_through_its_public_host(self):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = str(probe.getsockname()[1])
        state = self.root / "state"
        process = subprocess.Popen(
            [sys.executable, "-m", "clearpath.partners", "--state-dir", str(state), "--port", port,
             "--public-origin", "https://clearpath.example.test"],
            cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        self.addCleanup(lambda: (process.terminate(), process.communicate(timeout=5)))
        self.assertEqual(process.stdout.readline(),
                         "Pairing service listening at https://clearpath.example.test\n")
        result = run_ops("mail-status", str(state), "https://clearpath.example.test", "--port", port)
        self.assertEqual(result.stdout, "off\n")
        # The service refuses a request for any other host, as it does behind Tailscale Funnel.
        result = run_ops("mail-status", str(state), "https://other.example.test", "--port", port)
        self.assertEqual(result.stdout, "not answering\n")

class AdminBackupTests(TemporaryState):
    """deploy/admin.sh's backup and download, with the backup itself replaced by a fake file.

    The real script needs root and systemd. Here it runs as the current user, which may give a
    file to itself, and getent answers with a temp folder as that user's home.
    """

    def setUp(self):
        super().setUp()
        self.home = self.root / "home"
        self.home.mkdir(mode=0o700)
        self.backups = self.root / "backups"
        self.backups.mkdir(mode=0o700)
        tools = self.root / "bin"
        tools.mkdir()
        getent = tools / "getent"
        getent.write_text(f"#!/bin/sh\necho \"$2:x:1:1::{self.home}:/bin/bash\"\n")
        getent.chmod(0o755)
        self.path = f"{tools}:{os.environ['PATH']}"

    def admin(self, command, sudo_user, fake_backup=True):
        fake = """
            make_backup() {
                saved=$BACKUPS/clearpath-20260101T000000Z.tar.gz
                echo backup > "$saved"
            }""" if fake_backup else ""
        script = f"""
            source {ROOT / 'deploy/admin.sh'}
            BACKUPS={self.backups}
            STATE={self.root / 'state'}
            {fake}
            {command}
        """
        env = {"PATH": self.path, "HOME": str(self.root)}
        if sudo_user is not None:
            env["SUDO_USER"] = sudo_user
        return subprocess.Popen(["bash", "-c", script], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, env=env)

    def run_admin(self, command, sudo_user, stdin=""):
        process = self.admin(command, sudo_user)
        output, error = process.communicate(stdin, timeout=10)
        return process.returncode, output, error

    def user(self):
        return subprocess.run(["id", "-un"], capture_output=True, text=True).stdout.strip()

    def test_status_says_a_backup_is_one_hour_old_in_the_singular(self):
        code, output, _ = self.run_admin("for h in 0 1 2 36; do hours_old $h; done", None)
        self.assertEqual((code, output.splitlines()),
                         (0, ["0 hours old", "1 hour old", "2 hours old", "36 hours old"]))

    def test_backup_says_the_server_copy_cannot_be_downloaded(self):
        saved = f"{self.backups}/clearpath-20260101T000000Z.tar.gz"
        code, output, _ = self.run_admin("backup", self.user())
        self.assertEqual(code, 0)
        self.assertEqual(output.splitlines(), [
            "Saved on the server: " + saved,
            "That folder can't be downloaded. To download a copy, run: sudo clearpath-admin download",
        ])
        # The nightly backup has no sudo user, so its log has only the path.
        code, output, _ = self.run_admin("backup", None)
        self.assertEqual((code, output), (0, f"Saved on the server: {saved}\n"))

    def real_backup(self, failing=""):
        """`backup` with the real make_backup and archive_stopped; systemd, root and ops are stubbed."""
        log = self.root / "calls"
        command = f"""
            running() {{ return 0; }}
            systemctl() {{ echo "systemctl $*" >> {log}; }}
            install() {{ mkdir -p "${{@: -1}}"; }}
            find() {{ :; }}
            ops_as_service() {{ echo "ops $1" >> {log}; [[ $1 != "{failing}" ]]; }}
            ops() {{ echo "ops $1" >> {log}; [[ $1 != "{failing}" ]] && echo backup > "$3"; }}
            backup
        """
        process = self.admin(command, None, fake_backup=False)
        output, _ = process.communicate(timeout=10)
        return process.returncode, output, log.read_text().splitlines()

    def test_backup_stops_the_service_for_the_copy_and_starts_it_again(self):
        code, output, calls = self.real_backup()
        self.assertEqual(code, 0)
        saved, = self.backups.iterdir()
        self.assertEqual(output, f"Saved on the server: {saved}\n")
        self.assertEqual(calls, ["systemctl stop clearpath.service", "ops settle", "ops archive",
                                 "systemctl start clearpath.service"])

    def test_a_failed_backup_is_never_reported_as_saved(self):
        for failing in ("settle", "archive"):
            with self.subTest(failing):
                code, output, calls = self.real_backup(failing)
                self.assertNotEqual(code, 0)
                self.assertNotIn("Saved", output)
                self.assertEqual(list(self.backups.iterdir()), [])
                # The service is started again even though the backup failed.
                self.assertEqual(calls[-1], "systemctl start clearpath.service")
                if failing == "settle":
                    self.assertNotIn("ops archive", calls)
                (self.root / "calls").unlink()

    def start_download(self):
        process = self.admin("download", self.user())
        self.addCleanup(process.kill)
        copy = Path(process.stdout.readline().strip())
        self.assertEqual(copy, self.home / "clearpath-20260101T000000Z.tar.gz")
        self.assertEqual(copy.read_text(), "backup\n")
        self.assertEqual(stat.S_IMODE(copy.stat().st_mode), 0o600)
        self.assertEqual(copy.stat().st_uid, os.getuid())
        self.assertIn("click Download file", process.stdout.readline())
        return process, copy

    def assert_only_the_server_backup_is_left(self, copy):
        self.assertFalse(copy.exists())
        self.assertEqual(list(self.home.iterdir()), [])
        self.assertEqual([path.name for path in self.backups.iterdir()], ["clearpath-20260101T000000Z.tar.gz"])

    def test_download_copy_is_private_to_the_user_and_deleted_after_enter(self):
        process, copy = self.start_download()
        output, _ = process.communicate("\n", timeout=10)
        self.assertEqual(process.returncode, 0)
        self.assertIn("Deleted the copy.", output)
        self.assert_only_the_server_backup_is_left(copy)

    def test_download_copy_is_deleted_when_the_window_closes_or_the_command_stops(self):
        for name in ("SIGHUP", "SIGINT", "SIGTERM"):
            with self.subTest(name):
                process, copy = self.start_download()
                process.send_signal(getattr(signal, name))
                process.communicate(timeout=10)
                self.assertNotEqual(process.returncode, 0)
                self.assert_only_the_server_backup_is_left(copy)

    def test_download_copy_is_deleted_when_input_ends(self):
        process, copy = self.start_download()
        process.communicate("", timeout=10)
        self.assertEqual(process.returncode, 0)
        self.assert_only_the_server_backup_is_left(copy)

    def test_download_copy_is_deleted_when_nobody_answers(self):
        process = self.admin("DOWNLOAD_WAIT=1; download", self.user())
        self.addCleanup(process.kill)
        copy = Path(process.stdout.readline().strip())
        self.assertTrue(copy.exists())
        # Input stays open: only the wait running out ends the command.
        output = process.stdout.read()
        self.assertEqual(process.wait(timeout=10), 0)
        self.assertIn("It is deleted anyway in 0 minutes", output)
        self.assertIn("Deleted the copy.", output)
        self.assert_only_the_server_backup_is_left(copy)

    def test_download_for_an_unknown_account_says_so(self):
        (self.root / "bin/getent").write_text("#!/bin/sh\nexit 2\n")
        code, output, error = self.run_admin("download", "nobody-here")
        self.assertEqual((code, output), (1, ""))
        self.assertEqual(error, "clearpath-admin: Couldn't find the home folder of nobody-here.\n")
        self.assertEqual(list(self.backups.iterdir()), [])

    def test_download_needs_a_person_behind_sudo(self):
        for sudo_user in (None, "root"):
            with self.subTest(sudo_user=sudo_user):
                code, output, error = self.run_admin("download", sudo_user)
                self.assertEqual((code, output), (1, ""))
                self.assertEqual(error, "clearpath-admin: Run it with sudo from your own account.\n")
                self.assertEqual(list(self.backups.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
