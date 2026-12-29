#!/usr/bin/env python3
"""Refuse to publish a catalog that lost a big share of a source's cameras or live video.

The builder skips a Caltrans district or a whole source whose feed fails when it has no
published copy to fall back on, so one bad feed doesn't sink a local run. In the scheduled
build that would push a hole in coverage to every phone, so the workflow runs this first and
keeps the published copy when it fails. Caltrans districts are counted on their own too:
most hold too small a share of Caltrans for a lost one to show in its total. A district's drop
is only ever a warning: it never stops the publish. Cameras with live video are counted per
source too: a stream check gone wrong clears their video but leaves the cameras.

Usage: python3 tools/check_catalog.py NEW [PUBLISHED] [--max-drop 0.2]
Exits 1 if, in NEW, any source in PUBLISHED lost more than --max-drop of its cameras or of those
with live video. A Caltrans district that lost more than --max-drop of its cameras only warns.
"""

import argparse
import json
import os
import sys
from collections import Counter

from build_catalog import warn

def counts(path):
    """Cameras per source and per Caltrans district (the d4 in the id ca-d4-12), and those
    with live video per source."""
    with open(path) as f:
        cameras = json.load(f)["cameras"]
    by_group = Counter(cam["source"] for cam in cameras)
    by_group.update(f"caltrans {cam['id'].split('-')[1].upper()}" for cam in cameras if cam["source"] == "caltrans")
    return by_group, Counter(cam["source"] for cam in cameras if cam.get("hlsURL"))


def lost_too_many(what, new, old, max_drop):
    """Print each group's count before and after; True if any source dropped by more than
    max_drop. A district (the groups with a space) that did only warns."""
    failed = False
    for group, before in sorted(old.items()):
        after = new.get(group, 0)
        over = after < before * (1 - max_drop)
        blocks = over and " " not in group
        failed |= blocks
        print(f"check: {group} {what} {before} -> {after}{'  (too few)' if blocks else ''}", file=sys.stderr)
        if over and not blocks:
            warn(f"check: {group} dropped from {before} to {after} {what}; publishing anyway")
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
        sys.exit(f"check: a source lost more than {args.max_drop:.0%} of its {' and '.join(lost)}; not publishing")


if __name__ == "__main__":
    main()
