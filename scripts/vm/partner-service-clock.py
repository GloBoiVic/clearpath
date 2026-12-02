"""Runs the partner service on loopback with a clock a test can move forward. Disposable VM only.

The service's own clock ignores changes to the system date, so a VM check of the 24-hour and
weekly partner email moves this clock instead: write a number of seconds to the offset file.
Copy it next to the `clearpath` package and run it there with `python3`.
"""

import argparse
import os
from pathlib import Path
import sys
import time

from clearpath.partners import Pairing, PairingServer


def fixture_clock(offset_file):
    """Wall time plus the seconds in `offset_file`, or plus nothing while it doesn't exist."""
    def clock():
        try:
            offset = float(offset_file.read_text(encoding="ascii"))
        except FileNotFoundError:
            offset = 0.0
        return time.time() + offset
    return clock


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state-dir", type=Path, required=True)
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--offset-file", type=Path, required=True)
    args = parser.parse_args()
    os.umask(0o077)
    with PairingServer(args.port, Pairing(args.state_dir, clock=fixture_clock(args.offset_file))) as server:
        print(f"Pairing service listening at {server.origin}", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
