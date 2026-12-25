#!/usr/bin/env python3
"""Thin delegating wrapper for the shared to_epub.py converter and Send-to-Kindle pusher.

Always delegates directly to skills/install-githubsync/scripts/to_epub.py so both
skills share the exact same implementation with zero drift.
"""

from __future__ import annotations

import runpy
import sys
from pathlib import Path

CANONICAL_SCRIPT = (
    Path(__file__).resolve().parents[2]
    / "install-githubsync"
    / "scripts"
    / "to_epub.py"
)


def main() -> int:
    if not CANONICAL_SCRIPT.is_file():
        print(
            f"Error: shared converter not found at {CANONICAL_SCRIPT}.\n"
            "Run from a full checkout of githubsync.koplugin (which includes "
            "skills/install-githubsync/scripts/to_epub.py).",
            file=sys.stderr,
        )
        return 1
    runpy.run_path(str(CANONICAL_SCRIPT), run_name="__main__")
    return 0


if __name__ == "__main__":
    sys.exit(main())
