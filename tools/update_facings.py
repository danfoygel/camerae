#!/usr/bin/env python3
"""Learn which way unlabeled cameras look, a few each day, and record it in facings.json.

The Facings workflow runs this several times a day, because GitHub starts scheduled runs hours
late: whichever runs land in daylight share the day's --cameras, and the rest find nothing to
do. tools/build_catalog.py then copies the settled facings into the catalog. Each run:

1. Looks up which side of the road some more poles are on (camera_side.py), a few map
   queries at a time, since the public OpenStreetMap server is shared.
2. Shows Claude a fresh snapshot from cameras where the sun is well up (camera_facing.py) and
   records each answer. Cameras partway to a settled facing go first, then ones never looked at, then the
   ones looked at longest ago.

A camera gives at most one answer a day. Its facing is settled once its last answers, at
least AGREE of them and up to KEEP, all agree. Operators turn some cameras, so an answer that
disagrees withdraws the facing until KEEP answers in a row agree again.

Cameras whose names say which way they look are left out: the app reads the name.

Usage: python3 tools/update_facings.py --catalog cameras.json --facings facings.json
           [--cameras 150] [--map-queries 8] [--model claude-opus-5-6]
"""

import argparse
import concurrent.futures
import json
import os
import sys
import tempfile
from datetime import datetime, timedelta, timezone

import camera_facing
import camera_side

AGREE = 3   # answers, each from a different day, before a facing counts
KEEP = 5    # answers remembered; one that disagrees must age out of these
MIN_SUN_HEIGHT = 10  # degrees above the horizon; lower than this, pictures are dim or full of glare
NOT_LOOKED_UP = "not looked up"


def local_day(now):
    """The date by Pacific standard time. By UTC, one California afternoon would be two days."""
    return (now - timedelta(hours=8)).date().isoformat()


def sunlit(cam, now):
    return camera_facing.sun_position(cam["lat"], cam["lon"], now.timestamp())[1] >= MIN_SUN_HEIGHT


def settled(answers):
    """The bearing that all of a camera's remembered answers agree on, or None."""
    bearings = [bearing for _, bearing in answers]
    if len(bearings) < AGREE or any(camera_side.angle(b, bearings[-1]) > 90 for b in bearings):
        return None
    return bearings[-1]


def record(entry, day, bearing):
    """Note that a camera was looked at, and what it showed (None: no answer)."""
    entry["checked"] = day
    if bearing is not None:
        entry["answers"] = (entry.get("answers", []) + [[day, bearing]])[-KEEP:]
    facing = settled(entry.get("answers", []))
    if facing is None:
        entry.pop("facing", None)
    else:
        entry["facing"] = facing


def sync(facings, cameras):
    """Match the record to the catalog: add new cameras, drop gone ones, restart moved ones."""
    by_id = {c["id"]: c for c in cameras}
    for cid in list(facings):
        cam = by_id.get(cid)
        if not cam or (facings[cid]["lat"], facings[cid]["lon"]) != (cam["lat"], cam["lon"]):
            del facings[cid]
    for cid, cam in by_id.items():
        if cid not in facings:
            side = {"status": NOT_LOOKED_UP if camera_side.highway_numbers(cam) else "no highway number"}
            facings[cid] = {"lat": cam["lat"], "lon": cam["lon"], "side": side}


def look_up_sides(facings, cameras, queries):
    todo = [c for c in cameras if facings[c["id"]]["side"]["status"] == NOT_LOOKED_UP]
    todo.sort(key=lambda c: (c["source"], round(c["lat"], 1), c["lon"], c["id"]))
    with tempfile.TemporaryDirectory() as cache:
        for n in range(queries):
            batch = todo[n * camera_side.BATCH:(n + 1) * camera_side.BATCH]
            if not batch:
                break
            try:
                ways = camera_side.ways_near(batch, cache)
            except (OSError, ValueError) as exc:  # refused or overloaded: leave the rest for tomorrow
                print(f"map: {exc}; stopping lookups for today", file=sys.stderr)
                break
            for cam in batch:
                facings[cam["id"]]["side"] = camera_side.find_side(cam, ways)
    left = sum(1 for e in facings.values() if e["side"]["status"] == NOT_LOOKED_UP)
    clear = sum(1 for e in facings.values() if e["side"]["status"] == "clear")
    print(f"map: {clear} cameras with a clear side, {left} still to look up", file=sys.stderr)


def last_tried(entry):
    """The last day a camera counted toward the daily total, even if the call to Claude failed."""
    return max(entry.get("tried", ""), entry.get("checked", ""))


def choose(facings, cameras, now, daily):
    """The cameras to look at now, leaving out what earlier runs today used of the daily count."""
    day = local_day(now)
    left = daily - sum(last_tried(e) == day for e in facings.values())

    def rank(cam):
        entry = facings[cam["id"]]
        partway = 0 < len(entry.get("answers", [])) < AGREE
        return (0 if partway else 1 if "checked" not in entry else 2, entry.get("checked", ""), cam["id"])

    ready = [c for c in cameras if facings[c["id"]]["side"]["status"] == "clear"
             and last_tried(facings[c["id"]]) < day and sunlit(c, now)]
    return sorted(ready, key=rank)[:max(left, 0)]


def save(facings, path):
    """Replace the record in one step, so a run stopped partway leaves a readable file."""
    with open(path + ".new", "w") as f:
        json.dump(facings, f, indent=0, sort_keys=True)
    os.replace(path + ".new", path)


def look(facings, chosen, day, model, path):
    """Saves after each call to Claude, so a run that is cut short keeps what it learned.
    Returns how many calls worked, and how many were made."""
    # Before any call: one that fails or is cut off may still have used Claude, and the day's
    # later runs mustn't spend it again.
    for cam in chosen:
        facings[cam["id"]]["tried"] = day
    save(facings, path)
    with tempfile.TemporaryDirectory() as folder, \
            concurrent.futures.ThreadPoolExecutor(camera_facing.WORKERS) as pool:
        images = []
        for cam, image in zip(chosen, pool.map(lambda c: camera_facing.snapshot(c, folder), chosen)):
            if image:
                images.append((cam["id"], image))
            else:
                record(facings[cam["id"]], day, None)  # or an unreachable host would be picked every day
        size = camera_facing.IMAGES_PER_CALL
        jobs = [pool.submit(camera_facing.ask, images[i:i + size], model) for i in range(0, len(images), size)]
        worked = answered = 0
        for job in concurrent.futures.as_completed(jobs):
            try:
                views, _ = job.result()
            except Exception as exc:  # not recorded, so these cameras keep their place in line for tomorrow
                print(f"claude: {exc}", file=sys.stderr)
                continue
            worked += 1
            for cid, view in views.items():
                bearing, _ = camera_facing.facing(facings[cid]["side"], view)
                record(facings[cid], day, bearing)
                answered += bearing is not None
            save(facings, path)
    print(f"looked at {len(images)} of {len(chosen)} cameras, {answered} answers", file=sys.stderr)
    return worked, len(jobs)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--catalog", required=True)
    ap.add_argument("--facings", required=True, help="read and updated in place; created if missing")
    ap.add_argument("--cameras", type=int, default=150, help="snapshots to look at per day, over all runs")
    ap.add_argument("--map-queries", type=int, default=8)
    ap.add_argument("--model", default="claude-opus-5-6")
    args = ap.parse_args()

    with open(args.catalog) as f:
        cameras = [c for c in json.load(f)["cameras"]
                   if c["snapshotURL"] and camera_facing.label(c["name"]) is None]
    facings = {}
    if os.path.exists(args.facings):
        with open(args.facings) as f:
            facings = json.load(f)

    now = datetime.now(timezone.utc)
    sync(facings, cameras)
    look_up_sides(facings, cameras, args.map_queries)
    save(facings, args.facings)
    worked, calls = look(facings, choose(facings, cameras, now, args.cameras), local_day(now), args.model, args.facings)
    save(facings, args.facings)
    print(f"{sum('facing' in e for e in facings.values())} settled facings", file=sys.stderr)
    if calls and not worked:
        sys.exit("every call to Claude failed; is CLAUDE_CODE_OAUTH_TOKEN still good?")


if __name__ == "__main__":
    main()
