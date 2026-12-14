#!/usr/bin/env python3
"""Keep log files small: a file over 1 MiB is renamed to <file>.1 (replacing the
previous one). Writers open the file per append, so the next write starts a new file.

Usage: cleanup.py FILE [FILE ...]
"""
import os
import sys

LIMIT = 1024 * 1024


def main():
    for path in sys.argv[1:]:
        if not os.path.islink(path) and os.path.isfile(path) and os.path.getsize(path) > LIMIT:
            os.replace(path, path + '.1')


if __name__ == '__main__':
    main()
