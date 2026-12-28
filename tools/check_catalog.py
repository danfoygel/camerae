#!/usr/bin/env python3
"""Refuse to publish a catalog that lost a big share of a source's cameras, or of its live video.

The builder skips a Caltrans district whose feed fails, and a source that fails outright
when it has no published copy to fall back on, so one bad feed doesn't sink a local run. In
the scheduled build that would push a hole in coverage to every phone, so the workflow runs
this first and keeps the published copy when it fails. Cameras with live video are counted
on their own too: a stream check gone wrong clears their video but leaves the cameras.

Usage: python3 tools/check_catalog.py NEW [PUBLISHED] [--max-drop 0.2]
Exits 1 if any source in PUBLISHED lost more than --max-drop of its cameras, or of those with
live video, in NEW, or is missing.
"""

import argparse
import json
import os
import sys
from collections import Counter


def counts(path):
    """Cameras per source, and those with live video per source."""
    with open(path) as f:
        cameras = json.load(f)["cameras"]
    return Counter(cam["source"] for cam in cameras), Counter(cam["source"] for cam in cameras if cam.get("hlsURL"))


def lost_too_many(what, new, old, max_drop):
    """Print each source's count before and after; True if any dropped by more than max_drop."""
    failed = False
    for source, before in sorted(old.items()):
        after = new.get(source, 0)
        ok = after >= before * (1 - max_drop)
        failed |= not ok
        print(f"check: {source} {what} {before} -> {after}{'' if ok else '  (too few)'}", file=sys.stderr)
    return failed


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("new")
    parser.add_argument("published", nargs="?")
    parser.add_argument("--max-drop", type=float, default=0.2)
    args = parser.parse_args()

    new, new_live = counts(args.new)
    if not new:
        sys.exit("check: the new catalog has no cameras")
    if not args.published or not os.path.exists(args.published):
        print(f"check: nothing published yet; {sum(new.values())} cameras", file=sys.stderr)
        return

    old, old_live = counts(args.published)
    lost = [what for what, now, before in (("cameras", new, old), ("live video", new_live, old_live))
            if lost_too_many(what, now, before, args.max_drop)]
    if lost:
        sys.exit(f"check: a source lost more than {args.max_drop:.0%} of its {' and '.join(lost)}; not publishing")


if __name__ == "__main__":
    main()
