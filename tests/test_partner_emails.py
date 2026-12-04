"""The partner emails' two parts. Tests that read an email through `fixtures.partner_mail.plain`
also check its HTML part, so every email kind the other tests send is checked there too."""

from email import message_from_bytes, policy
import re
import unittest

from clearpath.decisions import COPY, invitation, message
from fixtures.partner_mail import Elements, check, html, plain

ORIGIN = "https://partners.example.test"
# A synthetic token, built at runtime so it reads as no secret.
TOKEN = "A" * 43


class PartnerEmailTests(unittest.TestCase):
    def test_the_buttons_are_labelled_with_the_approved_page_titles(self):
        self.assertEqual(COPY["review"], "Review invitation")
        self.assertEqual(COPY["pages"]["siteRemoval"], "Review site removal")
        self.assertEqual(COPY["change"]["page"], "Review partner change")
        self.assertEqual(COPY["removal"]["page"], "Review partner removal")

    def test_the_invitation_keeps_its_plain_text_and_adds_the_button(self):
        link = f"{ORIGIN}/invite/primary#{TOKEN}"
        mail = invitation("primary", "primary@example.test", link)
        self.assertEqual(plain(mail), "You have been invited to be a Clearpath primary partner. "
                                      "Open this link to review and accept the invitation.\n\n" + link + "\n")
        elements = Elements()
        elements.feed(html(mail))
        self.assertEqual(elements.links, [[link, "Review invitation"]])

    def test_the_icon_stands_alone_above_the_title(self):
        source = html(invitation("primary", "primary@example.test", f"{ORIGIN}/invite/primary#{TOKEN}"))
        elements = Elements()
        elements.feed(source)
        self.assertIn(("alt", "Clearpath"), elements.attributes)
        # Some mail apps ignore the width and height attributes, so the style sets the size too.
        self.assertIn(("width", "48"), elements.attributes)
        self.assertIn("width:48px;height:48px;max-width:48px", source)
        # The name appears only where the subject and the text put it, not beside the icon.
        header = source[source.index("<body"):source.index("<h1")]
        self.assertNotIn(">Clearpath<", header)

    def test_only_the_button_has_colors_of_its_own(self):
        # The mail app's background fills its whole window; an email's own stops where the content does.
        source = html(invitation("primary", "primary@example.test", f"{ORIGIN}/invite/primary#{TOKEN}"))
        button = re.search(r'<a class="cp-button"[^>]*>', source)[0]
        rule = re.search(r"\.cp-button \{[^}]*\}", source)[0]
        self.assertIn("background:", button)
        rest = source.replace(button, "").replace(rule, "")
        self.assertNotIn("background", rest)
        self.assertNotRegex(rest, r"(?<![-\w])color\s*:")

    def test_every_value_is_escaped(self):
        subject = 'Clearpath <b>"bold"</b> & \'more\''
        content = "Replace <script>alert(1)</script>@example.test\nwith a&b@example.test"
        link = f"{ORIGIN}/decision#{TOKEN}"
        mail = message("primary@example.test", subject, content, link, "Review <i>site</i> removal")
        source = html(mail)
        for markup in ("<b>", "<script>", "<i>", "a&b"):
            self.assertNotIn(markup, source)
        elements = Elements()
        elements.feed(source)
        self.assertEqual("".join(elements.heading), subject)
        self.assertEqual(elements.paragraphs, content.split("\n"))
        self.assertEqual(elements.links, [[link, "Review <i>site</i> removal"]])

    def test_a_link_in_a_value_stays_text_and_nothing_else_is_remote(self):
        content = "Clearpath received a request to unblock evil.example.\nSee https://evil.example/pixel.png"
        mail = message("primary@example.test", "Clearpath site removal request", content,
                       f"{ORIGIN}/decision#{TOKEN}", COPY["pages"]["siteRemoval"])
        elements = Elements()
        elements.feed(html(mail))
        self.assertEqual(elements.sources, ["cid:partner-icon@clearpath.invalid"])
        self.assertEqual([href for href, _ in elements.links], [f"{ORIGIN}/decision#{TOKEN}"])
        # The fixture's check refuses any address in the HTML other than the link.
        with self.assertRaisesRegex(AssertionError, r"^\['https://'\]$"):
            check(mail)

    def test_a_notice_has_no_button(self):
        mail = message("primary@example.test", COPY["quit"]["subject"], COPY["quit"]["body"])
        self.assertEqual(plain(mail), COPY["quit"]["body"] + "\n")
        self.assertNotIn("<a ", html(mail))

    def test_a_link_and_its_label_come_together(self):
        with self.assertRaises(ValueError):
            message("primary@example.test", "Subject", "Text", f"{ORIGIN}/decision#{TOKEN}")
        with self.assertRaises(ValueError):
            message("primary@example.test", "Subject", "Text", label="Review site removal")

    def test_the_email_survives_the_outbox_and_the_sender(self):
        mail = invitation("backup", "backup@example.test", f"{ORIGIN}/invite/backup#{TOKEN}")
        parsed = message_from_bytes(mail.as_bytes(), policy=policy.default)
        check(parsed)
        self.assertEqual(parsed.get_body(("plain",)).get_content(), plain(mail))
        # Lines stay within the SMTP limit.
        self.assertLessEqual(max(len(line) for line in mail.as_bytes().splitlines()), 998)


if __name__ == "__main__":
    unittest.main()
