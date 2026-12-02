"""Print the pairing code that connects the Clearpath app to this service, once.

The code is the service's public HTTPS origin, "#", and the owner key. Anyone holding it can
manage the partners, so paste it into Clearpath and keep it nowhere else.
"""

import argparse
from pathlib import Path
import sys
from urllib.parse import urlsplit

from .decisions import TOKEN


def valid_origin(text):
    """An HTTPS origin written as scheme and host, with an optional port, as --public-origin takes it."""
    try:
        origin = urlsplit(text)
        return (origin.scheme == "https" and bool(origin.hostname) and origin.username is None
                and origin.port != 0 and text == f"https://{origin.netloc}")
    except ValueError:
        return False


def pairing_code(state_dir, origin):
    if not valid_origin(origin):
        raise ValueError("Public origin must be an HTTPS origin without credentials or a path.")
    key = (state_dir / "owner-key").read_text(encoding="ascii")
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
