"""The partner web pages: one shared stylesheet and the app icon, a tight CSP, and copy that says
what a decision does. Synthetic @example.test partners on loopback only."""

import email
from html.parser import HTMLParser
from http.client import HTTPConnection
import json
import re
from pathlib import Path
import tempfile
from threading import Thread
import unittest
from urllib.parse import urlencode, urlsplit
from uuid import uuid4

from clearpath.decisions import COPY
from clearpath.partners import Pairing, PairingServer

PAGES = COPY["pages"]
ROOT = Path(__file__).resolve().parents[1]


class Elements(HTMLParser):
    def __init__(self):
        super().__init__()
        self.tags = []

    def handle_starttag(self, tag, attrs):
        self.tags.append((tag, dict(attrs)))


class PartnerPages(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name)
        self.server = PairingServer(0, Pairing(self.state, clock=lambda: 2_000_000_000))
        thread = Thread(target=self.server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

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
            response = connection.getresponse()
            return response.status, dict(response.getheaders()), response.read()
        finally:
            connection.close()

    def page(self, method, path, body=None, **options):
        status, headers, data = self.request(method, path, body, **options)
        return status, headers, data.decode("utf-8")

    def invite(self, role):
        self.assertEqual(self.request("POST", "/partners/" + role, {
            "email": role + "@example.test", "revision": 0}, owner=True)[0], 201)
        message = next(email.message_from_bytes(path.read_bytes())
                       for path in self.state.joinpath("mail").glob("*.eml")
                       if role + "@example.test" in path.read_text(errors="replace"))
        return urlsplit(message.get_payload(decode=True).decode().strip().splitlines()[-1])

    def test_the_stylesheet_and_icon_are_the_bundled_files(self):
        status, headers, css = self.request("GET", "/style.css")
        self.assertEqual(status, 200)
        self.assertEqual(headers["Content-Type"], "text/css; charset=utf-8")
        self.assertEqual(css, (ROOT / "clearpath/partner-pages.css").read_bytes())
        status, headers, icon = self.request("GET", "/icon.png")
        self.assertEqual(status, 200)
        self.assertEqual(headers["Content-Type"], "image/png")
        self.assertEqual(headers["X-Content-Type-Options"], "nosniff")
        self.assertTrue(icon.startswith(b"\x89PNG\r\n\x1a\n"))
        self.assertEqual(icon, (ROOT / "clearpath/partner-icon.png").read_bytes())

    def test_the_policy_allows_only_the_service_own_styles_and_images(self):
        _, headers, _ = self.request("GET", "/decision")
        policy = headers["Content-Security-Policy"]
        directives = dict(part.strip().split(" ", 1) for part in policy.split(";"))
        self.assertEqual(directives["default-src"], "'none'")
        self.assertEqual(directives["style-src"], "'self'")
        self.assertEqual(directives["img-src"], "'self'")
        self.assertEqual(directives["script-src"], "'self'")
        self.assertNotIn("unsafe", policy)
        self.assertNotIn("data:", policy)

    def test_every_page_starts_with_the_icon_and_name_and_no_inline_style_or_script(self):
        link = self.invite("primary")
        pages = [self.page("GET", path) for path in ("/decision", "/partner-change", "/partner-removal", link.path)]
        pages.append(self.page("POST", "/decision/confirm", {"token": "x" * 43, "choice": "deny"}, form=True))
        for status, _, html in pages:
            elements = Elements()
            elements.feed(html)
            tags = [tag for tag, _ in elements.tags]
            self.assertIn(("link", {"rel": "stylesheet", "href": "/style.css"}), elements.tags)
            self.assertIn(("img", {"src": "/icon.png", "alt": "", "width": "48", "height": "48"}), elements.tags)
            self.assertLess(tags.index("header"), tags.index("h1"))
            self.assertNotIn("style", tags)
            self.assertTrue(all("style" not in attrs and not any(k.startswith("on") for k in attrs)
                                for _, attrs in elements.tags))
            self.assertTrue(all(attrs.get("src") for tag, attrs in elements.tags if tag == "script"))

    def test_decision_pages_put_deny_first_and_say_the_answer_is_final(self):
        for path, kind in (("/decision", "site-removal"), ("/partner-change", "partner-change"),
                           ("/partner-removal", "partner-removal")):
            _, _, html = self.page("GET", path)
            deny, approve = PAGES["deny"][kind], PAGES["approve"][kind]
            self.assertLess(html.index(deny), html.index(approve))
            self.assertIn(PAGES["final"], html)
        self.assertIn("<h1>" + PAGES["siteRemoval"] + "</h1>", self.page("GET", "/decision")[2])

    def site_removal_token(self, request_id):
        self.request("POST", "/requests/site-removal", {"id": request_id, "domain": "blocked.example"}, owner=True)
        message = email.message_from_bytes(next(self.state.joinpath("mail", request_id).glob("*.eml")).read_bytes())
        return urlsplit(message.get_payload(decode=True).decode().strip().splitlines()[-1]).fragment

    def test_site_removal_results_say_what_happens_next(self):
        link = self.invite("backup")
        self.assertEqual(self.request("POST", link.path, {"token": link.fragment}, form=True)[0], 200)
        for choice, outcome in (("deny", "denied"), ("approve", "approved")):
            token = self.site_removal_token(str(uuid4()))
            status, _, html = self.page("POST", "/decision/confirm", {"token": token, "choice": choice}, form=True)
            self.assertEqual(status, 200)
            self.assertIn("<h1>" + PAGES[outcome] + "</h1>", html)
            self.assertIn(PAGES["next"]["site-removal"][outcome], html)

    def test_a_used_or_unknown_link_is_no_longer_available(self):
        link = self.invite("backup")
        self.request("POST", link.path, {"token": link.fragment}, form=True)
        token = self.site_removal_token(str(uuid4()))
        self.assertEqual(self.page("POST", "/decision/confirm", {"token": token, "choice": "deny"}, form=True)[0], 200)
        for used in (token, "x" * 43):
            status, _, html = self.page("POST", "/decision/confirm", {"token": used, "choice": "approve"}, form=True)
            self.assertEqual(status, 403)
            self.assertIn(PAGES["gone"], html)

    def test_the_copy_has_a_result_line_for_every_kind_and_answer(self):
        for kind in ("site-removal", "partner-change", "partner-removal"):
            self.assertTrue(PAGES["deny"][kind] and PAGES["approve"][kind])
            for outcome in ("approved", "denied"):
                self.assertTrue(PAGES["next"][kind][outcome])

    def test_the_decision_script_finds_the_description_first_and_says_gone_from_the_copy(self):
        for path in ("/decision", "/partner-change", "/partner-removal"):
            _, _, html = self.page("GET", path)
            # decision.js writes the request into the page's first paragraph.
            # Any p element counts, with or without attributes.
            self.assertEqual(re.search(r"<p[\s>]", html).start(), html.index("<p>Checking your decision link…</p>"))
        _, _, script = self.page("GET", "/decision.js")
        self.assertIn("show(" + json.dumps(PAGES["gone"]) + ")", script)
        # A used link hides the answer buttons and the final-answer line.
        self.assertIn("form.hidden = true;", script)
        self.assertIn("final.hidden = true;", script)

    def test_the_icon_carries_no_metadata(self):
        icon = (ROOT / "clearpath/partner-icon.png").read_bytes()
        for chunk in (b"eXIf", b"iTXt", b"tEXt", b"zTXt"):
            self.assertNotIn(chunk, icon)

    def test_the_invitation_says_what_partners_receive_and_acceptance_what_comes_next(self):
        link = self.invite("primary")
        _, _, html = self.page("GET", link.path)
        for line in PAGES["invitation"]:
            self.assertIn(line, html)
        status, _, html = self.page("POST", link.path, {"token": link.fragment}, form=True)
        self.assertEqual(status, 200)
        self.assertIn(PAGES["acceptedNext"], html)


if __name__ == "__main__":
    unittest.main()
