"""Reading partner emails in tests.

Every partner email has a plain-text part and an HTML part. `plain` checks that the HTML part says
the same thing and loads nothing remote, then returns the plain text, so each test that reads an
email also checks its HTML.
"""

from email import message_from_bytes, policy
from html import escape
from html.parser import HTMLParser
from pathlib import Path
import re
from urllib.parse import urlsplit

from clearpath.decisions import COPY

ICON = Path(__file__).parents[2].joinpath("clearpath/partner-icon.png").read_bytes()
# The button for each link, by the path the link opens: the title of that page.
LABELS = {"/invite/": COPY["review"], "/decision": COPY["pages"]["siteRemoval"],
          "/partner-change": COPY["change"]["page"], "/partner-removal": COPY["removal"]["page"]}
URL = re.compile(r"https?://\S+")
# Anything in the HTML that could name a server: a scheme, a protocol-relative address, or CSS that loads.
REMOTE = re.compile(r"[a-z][a-z0-9+.-]*://|(?<![:\w])//\w|url\(|@import|image-set\(", re.I)
# Attributes that load something in some mail app.
LOADS = {"srcset", "background", "poster", "lowsrc", "dynsrc", "data", "action", "formaction", "xlink:href"}


class Elements(HTMLParser):
    """The parts of the HTML a partner sees, with character references decoded."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.open, self.title, self.heading, self.paragraphs, self.links, self.sources = [], [], [], [], [], []
        self.attributes, self.tags = [], []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        self.tags.append(tag)
        self.attributes.extend(attrs.items())
        if tag == "a":
            self.links.append([attrs.get("href"), ""])
        if tag == "img":
            self.sources.append(attrs.get("src"))
        if tag not in ("meta", "img"):
            self.open.append(tag)

    def handle_endtag(self, tag):
        self.open.remove(tag)

    def handle_data(self, data):
        if "title" in self.open:
            self.title.append(data)
        elif "h1" in self.open:
            self.heading.append(data)
        elif "a" in self.open:
            self.links[-1][1] += data
        elif "p" in self.open:
            self.paragraphs.append(data)


def parts(message):
    """The email as its own policy-default object, whichever policy parsed it."""
    return message_from_bytes(message.as_bytes(), policy=policy.default)


def html(message):
    return parts(message).get_body(("html",)).get_content()


def split(text):
    """The plain text's lines, and the link on its own last line if there is one."""
    body = text.rstrip("\n")
    head, separator, last = body.rpartition("\n\n")
    if separator and URL.fullmatch(last):
        return [line for line in head.split("\n") if line], last
    return [line for line in body.split("\n") if line], None


def require(condition, detail=""):
    """Like assert, but holds when Python runs with -O."""
    if not condition:
        raise AssertionError(detail)


def check(message):
    message = parts(message)
    require(message.get_content_type() == "multipart/alternative", message.get_content_type())
    text_part, related = message.get_payload()
    require(text_part.get_content_type() == "text/plain")
    require(related.get_content_type() == "multipart/related" and related.get_param("type") == "text/html")
    html_part, image = related.get_payload()
    require(html_part.get_content_type() == "text/html")
    require(image.get_content_type() == "image/png" and image.get_content_disposition() == "inline")
    # No filename: Apple Mail shows a paperclip in the inbox for any part that has one.
    require(image.get_filename() is None, image.get_filename())
    require(image.get_content() == ICON)

    lines, link = split(text_part.get_content())
    elements = Elements()
    elements.feed(html_part.get_content())
    elements.close()
    require("".join(elements.title) == message["Subject"] == "".join(elements.heading), message["Subject"])
    require(elements.paragraphs == lines, (elements.paragraphs, lines))
    # The icon is the only image, and it is inside the email.
    require(elements.sources == ["cid:" + image["Content-ID"].strip("<>")], elements.sources)
    if link is None:
        require(elements.links == [], elements.links)
    else:
        route = urlsplit(link).path
        label = LABELS["/invite/"] if "/invite/" in route else LABELS["/" + route.rsplit("/", 1)[-1]]
        require(elements.links == [[link, label]], (elements.links, link))
    # Nothing remote: the only address anywhere in the HTML is the link itself, unchanged, and the
    # icon is the only thing it loads.
    source = html_part.get_content()
    require(all(value == link for name, value in elements.attributes if name == "href"), elements.attributes)
    require(all(value in elements.sources for name, value in elements.attributes if name == "src"))
    require(not any(name in LOADS for name, _ in elements.attributes), elements.attributes)
    require(not any(tag in ("link", "script", "iframe", "object", "embed", "video", "audio", "source", "base")
                     for tag in elements.tags), elements.tags)
    rest = source.replace(escape(link), "") if link else source
    require(not REMOTE.search(rest), REMOTE.findall(rest))


def plain(message):
    """The plain-text part of a partner email, after checking the HTML part matches it."""
    check(message)
    texts = [part for part in message.walk() if part.get_content_type() == "text/plain"]
    if len(texts) != 1:
        raise AssertionError(f"Expected one plain-text part, found {len(texts)}.")
    return texts[0].get_payload(decode=True).decode()
