import email
from http.client import HTTPConnection
import json
from pathlib import Path
import sqlite3
import tempfile
from threading import Thread
import unittest
from urllib.parse import urlencode, urlsplit
from uuid import uuid4

from clearpath.partners import Pairing, PairingServer
from fixtures.mail_sink import accept_all

WEEK = 7 * 24 * 60 * 60


class PartnerChanges(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name)
        self.mail = self.state / "mail"
        self.now = 2_000_000_000
        self.start()

    def start(self):
        server = PairingServer(0, Pairing(self.state, clock=lambda: self.now))
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.server = server
        self.addCleanup(self.stop, server, thread)

    @staticmethod
    def stop(server, thread):
        server.shutdown()
        server.server_close()
        thread.join()

    def request(self, method, path, body=None, *, owner=False, form=False):
        headers = {}
        if owner:
            headers["Authorization"] = "Bearer " + (self.state / "owner-key").read_text()
        if body is not None:
            headers["Content-Type"] = "application/x-www-form-urlencoded" if form else "application/json"
            body = urlencode(body) if form else json.dumps(body)
        connection = HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
        try:
            connection.request(method, path, body, headers)
            result = connection.getresponse()
            return result.status, result.read().decode()
        finally:
            connection.close()

    def owner(self, method, path, body=None):
        return self.request(method, path, body, owner=True)

    def slots(self):
        status, body = self.owner("GET", "/partners")
        self.assertEqual(status, 200)
        return json.loads(body)

    def setup_state(self):
        status, body = self.owner("GET", "/setup")
        self.assertEqual(status, 200)
        return json.loads(body)

    def finish(self, solo):
        return self.owner("POST", "/setup", {"solo": solo})[0]

    def invite(self, role, name, revision=0):
        return self.owner("POST", "/partners/" + role, {"email": name + "@example.test", "revision": revision})[0]

    def change(self, role, name, revision):
        return self.owner("POST", f"/partners/{role}/change",
                          {"email": name + "@example.test", "revision": revision})[0]

    def remove(self, role, revision):
        return self.owner("POST", f"/partners/{role}/remove", {"revision": revision})[0]

    def all_mail(self):
        return [email.message_from_bytes(path.read_bytes()) for path in self.mail.rglob("*.eml")]

    def links(self, name, subject):
        address = name + "@example.test"
        found = []
        for message in self.all_mail():
            if message["To"] == address and message["Subject"] == subject:
                found.append(urlsplit(message.get_payload(decode=True).decode().strip().splitlines()[-1]))
        return found

    def link(self, name, subject):
        found = self.links(name, subject)
        self.assertEqual(len(found), 1, (name, subject))
        return found[0]

    def accept(self, link):
        return self.request("POST", link.path, {"token": link.fragment}, form=True)[0]

    def partner(self, role, name, revision=0):
        self.assertEqual(self.invite(role, name, revision), 201)
        self.assertEqual(self.accept(self.links(name, "Clearpath partner invitation")[-1]), 200)

    def vote(self, link, choice):
        return self.request("POST", "/decision/confirm", {"token": link.fragment, "choice": choice}, form=True)

    def preview(self, link):
        status, body = self.request("POST", "/decision/preview", {"token": link.fragment}, form=True)
        return status, json.loads(body) if status == 200 else None

    def removal(self, request_id):
        status, body = self.owner("POST", "/requests/site-removal", {"id": request_id, "domain": "blocked.example"})
        self.assertEqual(status, 200)
        return json.loads(body)["outcome"]

    def notices(self, request_id):
        batch = self.mail / (request_id + "-applied")
        return {path.stem: email.message_from_bytes(path.read_bytes()) for path in batch.glob("*.eml")}

    def change_id(self):
        with sqlite3.connect(self.state / "pairing.sqlite3") as db:
            return db.execute("SELECT request_id FROM partner_changes ORDER BY rowid DESC").fetchone()[0]

    def test_setup_with_no_partner_requires_the_solo_acknowledgement_and_cannot_be_redone(self):
        self.assertEqual(self.request("POST", "/setup", {"solo": True})[0], 401)
        self.assertEqual(self.request("GET", "/setup")[0], 401)
        self.assertEqual(self.setup_state(), {"complete": False, "solo": False})
        self.assertEqual(self.finish(False), 409)
        self.assertEqual(self.owner("POST", "/setup", {"solo": "yes"})[0], 400)
        self.assertEqual(self.finish(True), 201)
        self.assertEqual(self.setup_state(), {"complete": True, "solo": True})
        self.assertEqual(self.finish(True), 409)
        # The lock is in force: a solo removal waits the full seven days.
        request_id = str(uuid4())
        self.assertEqual(self.removal(request_id), "pending")
        self.now += WEEK - 1
        self.assertEqual(self.removal(request_id), "pending")
        self.now += 1
        self.assertEqual(self.removal(request_id), "timed_out")

    def test_one_address_cannot_hold_both_partner_slots(self):
        self.partner("primary", "same")
        revision = self.slots()["backup"]["revision"]
        sent = len(self.all_mail())
        # The primary's address in any case is refused for the backup, and nothing is sent.
        status = self.owner("POST", "/partners/backup", {"email": "Same@Example.TEST", "revision": revision})[0]
        self.assertEqual(status, 422)
        self.assertEqual(len(self.all_mail()), sent)
        self.assertEqual(self.slots()["backup"]["status"], "empty")
        # The other way round: a change can't make the backup's address the primary.
        self.assertEqual(self.invite("backup", "other", revision), 201)
        primary = self.slots()["primary"]["revision"]
        self.assertEqual(self.change("primary", "other", primary), 422)
        self.assertEqual(self.change("primary", "new", primary), 201)
        # Nor can the backup take the address a pending change would give the primary.
        self.assertEqual(self.invite("backup", "new", revision + 1), 422)
        self.assertEqual(self.invite("backup", "third", revision + 1), 201)

    def test_a_primary_invitation_cannot_take_the_backups_address_and_stale_screens_still_conflict(self):
        self.assertEqual(self.invite("backup", "backup"), 201)
        # A stale revision is a conflict first, whatever the address.
        self.assertEqual(self.invite("primary", "backup", revision=5), 409)
        self.assertEqual(self.invite("primary", "backup"), 422)
        self.assertEqual(self.slots()["primary"]["status"], "empty")
        self.assertEqual(self.invite("primary", "primary"), 201)

    def test_pending_invitation_stays_freely_correctable_after_setup(self):
        self.assertEqual(self.invite("primary", "first"), 201)
        self.assertEqual(self.finish(True), 409)
        self.assertEqual(self.finish(False), 201)
        self.assertEqual(self.setup_state(), {"complete": True, "solo": False})
        self.assertEqual(self.invite("primary", "second", revision=1), 201)
        self.assertEqual(self.change("primary", "third", revision=2), 409)
        self.assertEqual(self.accept(self.link("first", "Clearpath partner invitation")), 403)
        self.assertEqual(self.accept(self.link("second", "Clearpath partner invitation")), 200)
        self.assertEqual(self.slots()["primary"]["status"], "accepted")

    def test_other_partner_approves_replacement_and_stale_links_cannot_undo_it(self):
        self.partner("primary", "old")
        self.partner("backup", "backup")
        self.assertEqual(self.finish(False), 201)
        revision = self.slots()["primary"]["revision"]
        old_invite = self.link("old", "Clearpath partner invitation")
        removal_id = str(uuid4())
        self.assertEqual(self.removal(removal_id), "pending")
        old_removal = self.link("old", "Clearpath site removal request")

        self.assertEqual(self.invite("primary", "direct", revision), 409)
        self.assertEqual(self.request("POST", "/partners/primary/change",
                                      {"email": "new@example.test", "revision": revision})[0], 401)
        self.assertEqual(self.change("primary", "new", revision - 1), 409)
        self.assertEqual(self.change("primary", "new", revision), 201)
        self.assertEqual(self.change("backup", "other", self.slots()["backup"]["revision"]), 409)
        slots = self.slots()
        self.assertEqual(slots["primary"]["status"], "accepted")
        self.assertEqual(slots["primary"]["change"], {"email": "new@example.test", "outcome": "pending"})

        old_change = self.link("old", "Clearpath partner change request")
        backup_change = self.link("backup", "Clearpath partner change request")
        self.assertEqual(old_change.path, "/partner-change")
        content = next(m for m in self.all_mail() if m["Subject"] == "Clearpath partner change request")
        self.assertIn("replace the primary partner old@example.test with new@example.test",
                      content.get_payload(decode=True).decode())
        status, page = self.request("GET", "/partner-change")
        self.assertEqual(status, 200)
        self.assertIn("Review partner change", page)
        self.assertIn('data-kind="partner-change"', page)
        self.assertEqual(self.preview(backup_change), (200, {
            "role": "primary", "current": "old@example.test", "email": "new@example.test",
        }))
        self.assertEqual(self.slots()["primary"]["change"]["outcome"], "pending")

        status, page = self.vote(backup_change, "approve")
        self.assertEqual(status, 200)
        self.assertIn("Request approved", page)
        self.assertIn("The new partner is invited, and the partner being replaced is notified.", page)
        slots = self.slots()
        self.assertEqual(slots["primary"]["email"], "new@example.test")
        self.assertEqual(slots["primary"]["status"], "pending")
        self.assertNotIn("change", slots["primary"])
        notices = self.notices(self.change_id())
        self.assertEqual(set(notices), {"new-partner", "replaced-partner"})
        self.assertEqual(notices["replaced-partner"]["To"], "old@example.test")
        self.assertIn("You are no longer the Clearpath primary partner. new@example.test has been invited",
                      notices["replaced-partner"].get_payload(decode=True).decode())

        # Every link the replaced partner holds is dead, and the decision is final.
        self.assertEqual(self.vote(old_change, "deny")[0], 403)
        self.assertEqual(self.vote(backup_change, "deny")[0], 403)
        self.assertEqual(self.vote(old_removal, "approve")[0], 403)
        self.assertEqual(self.preview(old_removal), (403, None))
        self.assertEqual(self.accept(old_invite), 403)
        self.assertEqual(self.slots()["primary"]["email"], "new@example.test")

        self.assertEqual(self.accept(self.link("new", "Clearpath partner invitation")), 200)
        self.assertEqual(self.slots()["primary"]["status"], "accepted")
        # The open removal still belongs to the remaining partner.
        self.assertEqual(self.vote(self.link("backup", "Clearpath site removal request"), "deny")[0], 200)
        self.assertEqual(self.removal(removal_id), "denied")

    def test_denied_change_keeps_the_partner_and_the_replaced_partner_can_approve_a_later_one(self):
        self.partner("primary", "old")
        revision = self.slots()["primary"]["revision"]
        self.assertEqual(self.change("primary", "first", revision), 201)
        status, page = self.vote(self.link("old", "Clearpath partner change request"), "deny")
        self.assertEqual(status, 200)
        self.assertIn("The current partner stays.", page)
        slots = self.slots()
        self.assertEqual((slots["primary"]["email"], slots["primary"]["status"]), ("old@example.test", "accepted"))
        self.assertEqual(slots["primary"]["change"], {"email": "first@example.test", "outcome": "denied"})
        self.assertEqual(self.links("first", "Clearpath partner invitation"), [])
        self.assertEqual(self.notices(self.change_id()), {})

        self.assertEqual(self.change("primary", "second", revision), 201)
        links = self.links("old", "Clearpath partner change request")
        self.assertEqual(len(links), 2)
        self.assertEqual(self.vote(links[0], "approve")[0] + self.vote(links[1], "approve")[0], 403 + 200)
        self.assertEqual(self.slots()["primary"]["email"], "second@example.test")
        self.assertEqual(set(self.notices(self.change_id())), {"new-partner", "replaced-partner"})

    def test_unanswered_change_applies_after_seven_days_and_late_votes_fail(self):
        self.partner("primary", "old")
        self.partner("backup", "backup")
        self.assertEqual(self.change("primary", "new", self.slots()["primary"]["revision"]), 201)
        late = self.link("backup", "Clearpath partner change request")
        # Until the mail server accepts both partners' email, the change can't time out.
        self.now += 4 * WEEK
        self.assertEqual(self.slots()["primary"]["change"]["outcome"], "pending")
        accept_all(self.server.pairing)
        self.now += WEEK - 1
        self.assertEqual(self.slots()["primary"]["change"]["outcome"], "pending")
        self.now += 1
        slots = self.slots()
        self.assertEqual((slots["primary"]["email"], slots["primary"]["status"]), ("new@example.test", "pending"))
        notices = self.notices(self.change_id())
        self.assertEqual(set(notices), {"new-partner", "replaced-partner", "other-partner"})
        self.assertEqual(notices["other-partner"]["To"], "backup@example.test")
        self.assertIn("Seven days passed without a decision, so Clearpath replaced the primary partner",
                      notices["other-partner"].get_payload(decode=True).decode())
        self.assertEqual(self.vote(late, "deny")[0], 403)
        self.assertEqual(self.slots()["primary"]["email"], "new@example.test")

    def test_replacement_restarts_the_window_for_a_removal_whose_only_link_was_withdrawn(self):
        self.partner("primary", "old")
        self.assertEqual(self.change("primary", "new", self.slots()["primary"]["revision"]), 201)
        change = self.link("old", "Clearpath partner change request")
        offline = self.state / "offline"
        self.mail.rename(offline)
        removal_id = str(uuid4())
        self.assertEqual(self.owner("POST", "/requests/site-removal",
                                    {"id": removal_id, "domain": "blocked.example"})[0], 503)
        offline.rename(self.mail)
        # The removal link to the replaced partner is still queued when the change applies.
        self.assertEqual(self.vote(change, "approve")[0], 200)
        self.assertEqual(self.removal(removal_id), "pending")
        self.assertEqual(list(self.mail.glob(removal_id + "/*.eml")), [])
        self.now += WEEK
        self.assertEqual(self.removal(removal_id), "timed_out")

    def test_approved_invitation_keeps_its_address_until_a_new_change_is_approved(self):
        self.partner("primary", "old")
        self.partner("backup", "backup")
        self.assertEqual(self.change("primary", "new", self.slots()["primary"]["revision"]), 201)
        self.assertEqual(self.vote(self.link("backup", "Clearpath partner change request"), "approve")[0], 200)
        slot = self.slots()["primary"]
        self.assertEqual((slot["email"], slot["status"], slot["approved"]), ("new@example.test", "pending", True))
        first = self.link("new", "Clearpath partner invitation")
        self.assertEqual(self.invite("primary", "mine", slot["revision"]), 409)
        self.assertEqual(self.invite("primary", "new", slot["revision"]), 201)
        self.assertEqual(self.accept(first), 403)
        with sqlite3.connect(self.state / "pairing.sqlite3") as db:
            db.execute("UPDATE invites SET expires_at = 0 WHERE role = 'primary'")
        slot = self.slots()["primary"]
        self.assertEqual(slot["status"], "expired")
        self.assertEqual(self.invite("primary", "mine", slot["revision"]), 409)
        self.assertEqual(self.slots()["primary"]["email"], "new@example.test")

        # Redirecting it is a new change, decided by the accepted partner.
        self.assertEqual(self.change("primary", "other", slot["revision"]), 201)
        self.assertEqual(self.invite("primary", "new", slot["revision"]), 409)
        self.assertEqual(self.links("new", "Clearpath partner change request"), [])
        batch = email.message_from_bytes((self.mail / self.change_id() / "backup.eml").read_bytes())
        link = urlsplit(batch.get_payload(decode=True).decode().strip().splitlines()[-1])
        self.assertEqual(self.vote(link, "approve")[0], 200)
        slot = self.slots()["primary"]
        self.assertEqual((slot["email"], slot["status"], slot["approved"]), ("other@example.test", "pending", True))
        self.assertEqual(self.accept(self.link("other", "Clearpath partner invitation")), 200)

    def test_approved_invitation_with_no_accepted_partner_changes_only_after_seven_days(self):
        self.partner("primary", "old")
        self.assertEqual(self.change("primary", "new", self.slots()["primary"]["revision"]), 201)
        self.assertEqual(self.vote(self.link("old", "Clearpath partner change request"), "approve")[0], 200)
        self.assertEqual(self.change("primary", "mine", self.slots()["primary"]["revision"]), 201)
        self.assertEqual(self.notices(self.change_id()), {})
        self.assertEqual(self.links("mine", "Clearpath partner invitation"), [])
        self.now += WEEK - 1
        self.assertEqual(self.slots()["primary"]["email"], "new@example.test")
        self.now += 1
        self.assertEqual(self.slots()["primary"]["email"], "mine@example.test")
        self.assertEqual(set(self.notices(self.change_id())), {"new-partner", "replaced-partner"})

    def test_other_partner_approves_removing_the_backup_and_its_links_die(self):
        self.partner("primary", "primary")
        self.partner("backup", "old")
        self.assertEqual(self.finish(False), 201)
        revision = self.slots()["backup"]["revision"]
        removal_id = str(uuid4())
        self.assertEqual(self.removal(removal_id), "pending")
        old_removal = self.link("old", "Clearpath site removal request")

        self.assertEqual(self.request("POST", "/partners/backup/remove", {"revision": revision})[0], 401)
        self.assertEqual(self.owner("POST", "/partners/backup/remove", {"revision": "1"})[0], 400)
        self.assertEqual(self.owner("POST", "/partners/backup/remove",
                                    {"revision": revision, "email": "x@example.test"})[0], 400)
        self.assertEqual(self.remove("backup", revision - 1), 409)
        self.assertEqual(self.remove("backup", revision), 201)
        # One partner change or removal is open at a time.
        self.assertEqual(self.remove("backup", revision), 409)
        self.assertEqual(self.change("primary", "other", self.slots()["primary"]["revision"]), 409)
        slots = self.slots()
        self.assertEqual(slots["backup"]["status"], "accepted")
        self.assertEqual(slots["backup"]["change"], {"remove": True, "outcome": "pending"})

        old_request = self.link("old", "Clearpath partner removal request")
        primary_request = self.link("primary", "Clearpath partner removal request")
        self.assertEqual(primary_request.path, "/partner-removal")
        content = next(m for m in self.all_mail() if m["Subject"] == "Clearpath partner removal request")
        self.assertIn("remove the backup partner old@example.test, with nobody in their place",
                      content.get_payload(decode=True).decode())
        status, page = self.request("GET", "/partner-removal")
        self.assertEqual(status, 200)
        self.assertIn("Review partner removal", page)
        self.assertIn('data-kind="partner-removal"', page)
        self.assertEqual(self.preview(primary_request), (200, {"role": "backup", "current": "old@example.test"}))

        status, page = self.vote(primary_request, "approve")
        self.assertEqual(status, 200)
        self.assertIn("Request approved", page)
        self.assertIn("The partner is removed and notified. No-one is invited in their place.", page)
        # The emptied slot keeps its revision, so the next partner's revisions continue from it.
        self.assertEqual(self.slots()["backup"], {"status": "empty", "revision": revision})
        self.assertEqual(self.slots()["primary"]["status"], "accepted")
        notices = self.notices(self.change_id())
        self.assertEqual(set(notices), {"removed-partner"})
        self.assertEqual(notices["removed-partner"]["To"], "old@example.test")
        self.assertEqual(notices["removed-partner"]["Subject"], "Clearpath partner removed")
        self.assertIn("You are no longer the Clearpath backup partner.",
                      notices["removed-partner"].get_payload(decode=True).decode())

        # Every link the removed partner holds is dead, and the decision is final.
        self.assertEqual(self.vote(old_request, "deny")[0], 403)
        self.assertEqual(self.vote(old_removal, "deny")[0], 403)
        self.assertEqual(self.preview(old_removal), (403, None))
        # Mail to them that is still in the outbox is not sent. The notice is.
        pairing = self.server.pairing
        self.assertFalse(pairing.wanted(self.mail / removal_id / "backup.eml", "old@example.test"))
        self.assertFalse(pairing.wanted(self.mail / ("check-in-" + str(uuid4())) / "backup.eml", "old@example.test"))
        self.assertTrue(pairing.wanted(self.mail / removal_id / "primary.eml", "primary@example.test"))
        self.assertTrue(pairing.wanted(self.mail / (self.change_id() + "-applied") / "removed-partner.eml",
                                       "old@example.test"))
        # The open removal still belongs to the remaining partner.
        self.assertEqual(self.vote(self.link("primary", "Clearpath site removal request"), "deny")[0], 200)
        self.assertEqual(self.removal(removal_id), "denied")
        # Filling the empty slot is an ordinary invitation. A request made from a screen that
        # still shows the removed partner can't match the next one.
        self.assertEqual(self.invite("backup", "next", 0), 409)
        self.assertEqual(self.invite("backup", "next", revision), 201)
        self.assertEqual(self.slots()["backup"]["status"], "pending")
        self.assertEqual(self.accept(self.link("next", "Clearpath partner invitation")), 200)
        self.assertEqual(self.slots()["backup"]["revision"], revision + 2)
        self.assertEqual(self.remove("backup", revision), 409)
        self.assertEqual(self.change("backup", "other", revision), 409)

    def test_the_only_partner_can_deny_or_approve_their_own_removal(self):
        self.partner("primary", "only")
        self.assertEqual(self.finish(False), 201)
        revision = self.slots()["primary"]["revision"]
        self.assertEqual(self.remove("backup", 0), 409)
        self.assertEqual(self.remove("primary", revision), 201)
        status, page = self.vote(self.link("only", "Clearpath partner removal request"), "deny")
        self.assertEqual(status, 200)
        self.assertIn("The partner stays.", page)
        slot = self.slots()["primary"]
        self.assertEqual((slot["email"], slot["status"]), ("only@example.test", "accepted"))
        self.assertEqual(slot["change"], {"remove": True, "outcome": "denied"})
        self.assertEqual(self.notices(self.change_id()), {})

        self.assertEqual(self.remove("primary", revision), 201)
        links = self.links("only", "Clearpath partner removal request")
        self.assertEqual(len(links), 2)
        # The first request's link died when it was denied.
        self.assertEqual(sorted(self.vote(link, "approve")[0] for link in links), [200, 403])
        self.assertEqual(self.slots()["primary"], {"status": "empty", "revision": revision})
        self.assertEqual(set(self.notices(self.change_id())), {"removed-partner"})
        # With no partner left, a site removal waits the full seven days, and setup stays complete.
        self.assertEqual(self.setup_state(), {"complete": True, "solo": False})
        request_id = str(uuid4())
        self.assertEqual(self.removal(request_id), "pending")
        self.assertEqual(self.links("only", "Clearpath site removal request"), [])
        self.now += WEEK
        self.assertEqual(self.removal(request_id), "timed_out")

    def test_unanswered_removal_applies_after_seven_days_and_the_other_partner_is_told(self):
        self.partner("primary", "old")
        self.partner("backup", "backup")
        revision = self.slots()["primary"]["revision"]
        self.assertEqual(self.remove("primary", revision), 201)
        late = self.link("backup", "Clearpath partner removal request")
        # Until the mail server accepts both partners' email, the removal can't time out.
        self.now += 4 * WEEK
        self.assertEqual(self.slots()["primary"]["change"]["outcome"], "pending")
        accept_all(self.server.pairing)
        self.now += WEEK - 1
        self.assertEqual(self.slots()["primary"]["status"], "accepted")
        self.now += 1
        slots = self.slots()
        self.assertEqual(slots["primary"], {"status": "empty", "revision": revision})
        # The backup stays the backup.
        self.assertEqual((slots["backup"]["email"], slots["backup"]["status"]), ("backup@example.test", "accepted"))
        notices = self.notices(self.change_id())
        self.assertEqual(set(notices), {"removed-partner", "other-partner"})
        self.assertEqual(notices["other-partner"]["To"], "backup@example.test")
        self.assertIn("Seven days passed without a decision, so Clearpath removed the primary partner old@example.test.",
                      notices["other-partner"].get_payload(decode=True).decode())
        self.assertEqual(self.vote(late, "deny")[0], 403)
        self.assertEqual(self.slots()["primary"]["status"], "empty")

    def test_removal_restarts_the_window_for_a_removal_whose_only_link_was_withdrawn(self):
        self.partner("primary", "old")
        self.assertEqual(self.remove("primary", self.slots()["primary"]["revision"]), 201)
        request = self.link("old", "Clearpath partner removal request")
        offline = self.state / "offline"
        self.mail.rename(offline)
        removal_id = str(uuid4())
        self.assertEqual(self.owner("POST", "/requests/site-removal",
                                    {"id": removal_id, "domain": "blocked.example"})[0], 503)
        offline.rename(self.mail)
        # The site-removal link to the removed partner is still queued when the removal applies.
        self.assertEqual(self.vote(request, "approve")[0], 200)
        self.assertEqual(self.removal(removal_id), "pending")
        self.assertEqual(list(self.mail.glob(removal_id + "/*.eml")), [])
        self.now += WEEK
        self.assertEqual(self.removal(removal_id), "timed_out")

    def test_removing_an_approved_invitation_withdraws_its_link(self):
        self.partner("primary", "old")
        self.partner("backup", "backup")
        self.assertEqual(self.change("primary", "new", self.slots()["primary"]["revision"]), 201)
        self.assertEqual(self.vote(self.link("backup", "Clearpath partner change request"), "approve")[0], 200)
        invitation = self.link("new", "Clearpath partner invitation")
        revision = self.slots()["primary"]["revision"]
        self.assertEqual(self.remove("primary", revision), 201)
        self.assertEqual(self.vote(self.link("backup", "Clearpath partner removal request"), "approve")[0], 200)
        self.assertEqual(self.slots()["primary"], {"status": "empty", "revision": revision})
        self.assertEqual(self.notices(self.change_id())["removed-partner"]["To"], "new@example.test")
        self.assertEqual(self.accept(invitation), 403)

    def test_an_unaccepted_invitation_is_not_removed_through_approval(self):
        self.assertEqual(self.invite("primary", "pending"), 201)
        self.assertEqual(self.remove("primary", self.slots()["primary"]["revision"]), 409)
        self.assertEqual(self.remove("primary", 0), 409)

    def test_a_database_from_before_removals_gains_emptied_slots_and_keeps_its_partners(self):
        self.partner("primary", "primary")
        with sqlite3.connect(self.state / "pairing.sqlite3") as db:
            db.execute("DROP TABLE emptied_slots")
        # Opening the older database adds the table; nothing in it changes.
        self.start()
        slots = self.slots()
        self.assertEqual((slots["primary"]["email"], slots["primary"]["status"]), ("primary@example.test", "accepted"))
        self.assertEqual(slots["backup"], {"status": "empty", "revision": 0})
        revision = slots["primary"]["revision"]
        self.assertEqual(self.remove("primary", revision), 201)
        self.assertEqual(self.vote(self.link("primary", "Clearpath partner removal request"), "approve")[0], 200)
        self.assertEqual(self.slots()["primary"], {"status": "empty", "revision": revision})
        self.assertEqual(self.invite("primary", "next", revision), 201)

    def test_uninstall_notice_closes_an_open_removal_with_nobody_removed(self):
        self.partner("primary", "primary")
        self.partner("backup", "backup")
        self.assertEqual(self.remove("backup", self.slots()["backup"]["revision"]), 201)
        link = self.link("primary", "Clearpath partner removal request")
        accept_all(self.server.pairing)
        self.assertEqual(self.owner("POST", "/uninstall", {})[0], 204)
        self.assertEqual(self.slots()["backup"]["change"], {"remove": True, "outcome": "denied"})
        self.assertEqual(self.vote(link, "approve")[0], 403)
        self.now += WEEK
        slot = self.slots()["backup"]
        self.assertEqual((slot["email"], slot["status"]), ("backup@example.test", "accepted"))
        self.assertEqual(self.notices(self.change_id()), {})

    def test_partner_change_ids_are_not_site_removals(self):
        self.partner("primary", "old")
        self.assertEqual(self.change("primary", "new", self.slots()["primary"]["revision"]), 201)
        change_id = self.change_id()
        self.assertEqual(self.owner("GET", "/requests/site-removal/" + change_id)[0], 404)
        self.assertEqual(self.owner("POST", "/requests/site-removal", {"id": change_id, "domain": "blocked.example"})[0], 409)
        self.assertEqual(self.vote(self.link("old", "Clearpath partner change request"), "approve")[0], 200)
        self.assertEqual(self.owner("GET", "/requests/site-removal/" + change_id)[0], 404)

    def test_requests_saved_before_partner_changes_open_as_site_removals(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            Pairing(state, clock=lambda: 0)
            with sqlite3.connect(state / "pairing.sqlite3") as db:
                db.executescript("""
                    DROP TABLE partner_changes;
                    CREATE TABLE old AS SELECT id, domain, deadline, outcome FROM requests;
                    DROP TABLE requests;
                    CREATE TABLE requests (
                        id TEXT PRIMARY KEY, domain TEXT NOT NULL, deadline REAL,
                        outcome TEXT NOT NULL CHECK (outcome IN ('pending', 'approved', 'denied', 'timed_out'))
                    );
                    DROP TABLE old;
                    DROP TABLE setup;
                    DROP TABLE invites;
                    CREATE TABLE invites (
                        role TEXT PRIMARY KEY CHECK (role IN ('primary', 'backup')),
                        email TEXT NOT NULL,
                        revision INTEGER NOT NULL CHECK (revision > 0),
                        token_hash BLOB UNIQUE,
                        expires_at INTEGER,
                        CHECK ((token_hash IS NULL) = (expires_at IS NULL))
                    );
                    INSERT INTO invites VALUES ('primary', 'saved@example.test', 2, NULL, NULL);
                """)
                saved = str(uuid4())
                db.execute("INSERT INTO requests VALUES (?, 'blocked.example', 5, 'pending')", (saved,))
            pairing = Pairing(state, clock=lambda: 0)
            self.assertEqual(pairing.decisions.status(saved),
                             {"id": saved, "domain": "blocked.example", "outcome": "pending"})
            self.assertEqual(pairing.setup(), {"complete": False, "solo": False})
            with sqlite3.connect(state / "pairing.sqlite3") as db:
                columns = [column[1] for column in db.execute("PRAGMA table_info(invites)")]
            self.assertIn("approved", columns)
            self.assertEqual(pairing.status()["primary"],
                             {"email": "saved@example.test", "revision": 2, "status": "accepted", "approved": False})


if __name__ == "__main__":
    unittest.main()
