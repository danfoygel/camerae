#!/usr/bin/env python3
"""Refuse to publish a catalog that lost a big share of a source's or Caltrans district's cameras,
or of a source's live video.

The builder skips a Caltrans district or a whole source whose feed fails when it has no
published copy to fall back on, so one bad feed doesn't sink a local run. In the scheduled
build that would push a hole in coverage to every phone, so the workflow runs this first and
keeps the published copy when it fails. Caltrans districts are counted on their own too:
most hold too small a share of Caltrans for a lost one to show in its total. So are cameras
with live video, per source: a stream check gone wrong clears their video but leaves the
cameras.

Usage: python3 tools/check_catalog.py NEW [PUBLISHED] [--max-drop 0.2]
Exits 1 if any source or Caltrans district in PUBLISHED lost more than --max-drop of its cameras,
or any source that share of those with live video, in NEW, or is missing.
"""

import argparse
import json
import os
import sys
from collections import Counter


def counts(path):
    """Cameras per source and per Caltrans district (the d4 in the id ca-d4-12), and those
    with live video per source."""
    with open(path) as f:
        cameras = json.load(f)["cameras"]
    by_group = Counter(cam["source"] for cam in cameras)
    by_group.update(f"caltrans {cam['id'].split('-')[1].upper()}" for cam in cameras if cam["source"] == "caltrans")
    return by_group, Counter(cam["source"] for cam in cameras if cam.get("hlsURL"))


def lost_too_many(what, new, old, max_drop):
    """Print each group's count before and after; True if any dropped by more than max_drop."""
    failed = False
    for group, before in sorted(old.items()):
        after = new.get(group, 0)
        ok = after >= before * (1 - max_drop)
        failed |= not ok
        print(f"check: {group} {what} {before} -> {after}{'' if ok else '  (too few)'}", file=sys.stderr)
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
        print(f"check: nothing published yet; {sum(n for group, n in new.items() if ' ' not in group)} cameras", file=sys.stderr)
        return

    old, old_live = counts(args.published)
    lost = [what for what, now, before in (("cameras", new, old), ("live video", new_live, old_live))
            if lost_too_many(what, now, before, args.max_drop)]
    if lost:
        sys.exit(f"check: a source or district lost more than {args.max_drop:.0%} of its {' and '.join(lost)}; not publishing")


if __name__ == "__main__":
    main()
