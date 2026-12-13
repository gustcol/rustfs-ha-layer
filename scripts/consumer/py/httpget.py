"""Print the body of each URL given on the command line, one after the other. Standard library only.

  httpget.py URL [URL ...]

Used to read the Collector's Prometheus output and the probe from inside a Docker network. Exit status 1 if a URL
cannot be read.
"""
from __future__ import annotations

import sys
import urllib.request


def main() -> int:
    rc = 0
    for url in sys.argv[1:]:
        try:
            sys.stdout.write(urllib.request.urlopen(url, timeout=15).read().decode("utf-8", "replace"))
        except OSError as e:
            print(f"# error {url}: {e.__class__.__name__}", file=sys.stderr)
            rc = 1
    return rc


if __name__ == "__main__":
    sys.exit(main())
