"""Print the pairing code that connects the Clearpath app to this service, once.

The code is the service's public HTTPS origin, "#", and the owner key. Anyone holding it can
manage the partners, so paste it into Clearpath and keep it nowhere else.
"""

import argparse
from pathlib import Path
import re
import sys

from .decisions import TOKEN

# The origins the app accepts (PartnerPairing.validOrigin): an ASCII host name of letters, digits,
# dots and hyphens, and an optional port from 1 to 65535, written without leading zeros.
ORIGIN = re.compile(r"https://([A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*)"
                    r"(?::([1-9][0-9]{0,4}))?", re.ASCII)


def valid_origin(text):
    """An HTTPS origin the app will accept: scheme, host and an optional port, nothing else."""
    match = ORIGIN.fullmatch(text)
    return bool(match) and len(text) <= 255 and (match[2] is None or int(match[2]) <= 65535)


def pairing_code(state_dir, origin):
    if not valid_origin(origin):
        raise ValueError("Public origin must be an HTTPS origin without credentials or a path.")
    try:
        key = (state_dir / "owner-key").read_text(encoding="ascii")
    except UnicodeDecodeError:
        raise ValueError("Invalid owner key.") from None
    if not TOKEN.fullmatch(key):
        raise ValueError("Invalid owner key.")
    return f"{origin}#{key}"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--state-dir", type=Path, required=True)
    parser.add_argument("--public-origin", required=True, help="The origin the service runs at")
    args = parser.parse_args()
    try:
        print(pairing_code(args.state_dir, args.public_origin))
    except (OSError, ValueError) as error:
        print(error if isinstance(error, ValueError) else "Could not read the owner key.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
