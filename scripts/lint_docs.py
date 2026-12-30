#!/usr/bin/env python3
"""Check the documentation of the `floki` package with `mojo doc`.

`mojo doc --Werror` also fails on warnings in the dependencies that `floki` imports, which cannot be fixed here.
This fails on any warning in `floki/`, and on any error, wherever it is. Warnings elsewhere are only printed.

Usage:
    pixi run lint_docs

Exits 1 if there is a problem to fix.
"""

import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PACKAGE = ROOT / "floki"
COMMAND = ["mojo", "doc", "--diagnose-missing-doc-strings", "-o", os.devnull, "./floki"]
WARNING = re.compile(r"^(?P<path>.+?):\d+:\d+: warning: ")


def main() -> int:
    result = subprocess.run(COMMAND, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    print(result.stdout, end="", flush=True)

    own = 0
    for line in result.stdout.splitlines():
        match = WARNING.match(line)
        if match and (ROOT / match["path"]).resolve().is_relative_to(PACKAGE):
            own += 1

    if result.returncode != 0:
        print("\n`mojo doc` failed.")
        return 1
    if own:
        print(f"\n{own} warning(s) in floki/. Fix them.")
        return 1
    print("\nNo documentation problems in floki/.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
