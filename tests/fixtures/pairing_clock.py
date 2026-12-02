"""Run the real pairing HTTP service against a fixture clock file.

Mail stays in the outbox, where tests read it. The mail sink accepts it each time the service
writes due mail, so decision windows start on the fixture clock.
"""

import argparse
from pathlib import Path
import os

from clearpath.partners import Pairing, PairingServer
from mail_sink import accept_all


parser = argparse.ArgumentParser()
parser.add_argument("state", type=Path)
parser.add_argument("clock", type=Path)
parser.add_argument("port", type=int, default=0, nargs="?")
args = parser.parse_args()
os.umask(0o077)
pairing = Pairing(args.state, clock=lambda: float(args.clock.read_text()))
advance = pairing.decisions.advance


def advance_and_accept(origin):
    advance(origin)
    accept_all(pairing)


pairing.decisions.advance = advance_and_accept
with PairingServer(args.port, pairing) as server:
    print(server.server_port, flush=True)
    server.serve_forever()
