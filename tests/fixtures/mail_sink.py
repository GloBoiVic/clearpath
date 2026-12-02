"""A stand-in for a mail server that accepts every outbox message at once. Nothing is sent.

It puts each message through the service's own send gate, as the SMTP sender does, so a decision
window starts as it would on acceptance and mail for a replaced partner is withdrawn. Accepted
files stay in the outbox, so tests read links there. The SMTP path itself is tested against the
loopback fixture in test_mail.py.
"""

from email import message_from_bytes, policy

from clearpath.mail import queued


def accept_all(pairing):
    for _, path in queued(pairing.mail):
        recipient = str(message_from_bytes(path.read_bytes(), policy=policy.default)["To"])
        if pairing.wanted(path, recipient):
            pairing.accepted(path, recipient)
        else:
            path.unlink()
