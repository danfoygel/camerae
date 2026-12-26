#!/usr/bin/env python3
"""Which way does each camera look?

Shows snapshots to Claude and asks only where the nearest lanes are: left or right of the
road's center line. With the pole's side of the road from camera_side.py, that gives the
facing: nearest lanes on the right means the camera looks the way they travel, on the left
means it looks against them.

update_facings.py uses this every day. Run on its own, it measures how well this works:
--score runs on cameras whose names state a facing ("Looking North") and reports accuracy.
Claude is never told a camera's name, road or side.

Usage: python3 tools/camera_side.py --work DIR          (first)
       python3 tools/camera_facing.py --work DIR --score [--limit N]
       python3 tools/camera_facing.py --work DIR --sample N   (unlabeled cameras)
Calls the signed-in `claude` CLI. Snapshots and answers are cached in DIR.
"""

import argparse
import base64
import collections
import concurrent.futures
import json
import math
import os
import random
import re
import subprocess
import sys
import urllib.request

from camera_side import BEARINGS, USER_AGENT, angle

IMAGES_PER_CALL = 6
WORKERS = 4
FACINGS = {"n": 0, "ne": 45, "e": 90, "se": 135, "s": 180, "sw": 225, "w": 270, "nw": 315}
WORD = r"(north(?:east|west)?|south(?:east|west)?|east|west|[ns][ew]?|[ew])"
# The same rules as CamCore's ViewDirection.
LABELS = [
    re.compile(r"\blooking\s+" + WORD + r"\b", re.IGNORECASE),
    re.compile(r"\b(north|south|east|west)\s+view\b", re.IGNORECASE),
    re.compile(r"^T[A-Z]?\d{2,3}([NSEW]) --"),
    re.compile(r"[-–]\s*(north|south|east|west)\s*(?:\(|$)", re.IGNORECASE),
    re.compile(r"\(([nsew])\)", re.IGNORECASE),
]

PROMPT = """You will see numbered snapshots from roadside traffic cameras in the United States, where \
traffic keeps right. For each one, judge the layout of the main road that runs away from the camera.

- view: "along" if the camera looks along a road that runs into the distance; "intersection" if a \
crosswalk, stop line or traffic-signal intersection lies in front of the camera, or it looks across the \
road; "unusable" if it is an error card, black, too dark or blurred, or shows no road.
- near_lanes: find the center line that separates the two directions of travel (a median, barrier, or \
yellow line). "right" if the lanes nearest the camera are to the right of it, "left" if they are to the \
left of it. "unclear" if you can't find the center line, only one direction is visible, or the camera \
is above the middle of the road. A frontage road or ramp is not part of the main road.
- near_traffic: for vehicles in those nearest lanes, "away" if you see their backs, "toward" if you see \
their fronts, "unclear" if there are none or you can't tell. Judge this from the vehicles alone, not \
from near_lanes.
- printed_view: the direction the text on the picture says the camera looks ("LOOKING SOUTH", "EAST \
VIEW", "(NORTH)", or a bare heading such as "NW"), else "none".
- printed_carriageway: the travel direction the text gives for the road the camera is on ("N-5", "SB 15", \
"RIV 215 SB", "W237", "S101" give N, S, S, W, S), else "none".
- sun: "ahead" if the camera looks toward the sun (glare on the road, vehicles in silhouette, shadows \
falling toward the camera); "behind" if the sun is behind it (sides facing the camera brightly lit, shadows \
falling away); "unclear" if overcast, or the light comes mostly from one side.
- confidence: "high" or "low" for near_lanes."""

SCHEMA = {
    "type": "object", "additionalProperties": False, "required": ["images"],
    "properties": {"images": {"type": "array", "items": {
        "type": "object", "additionalProperties": False,
        "required": ["number", "view", "near_lanes", "near_traffic", "printed_view",
                     "printed_carriageway", "sun", "confidence"],
        "properties": {
            "number": {"type": "integer"},
            "view": {"enum": ["along", "intersection", "unusable"]},
            "near_lanes": {"enum": ["left", "right", "unclear"]},
            "near_traffic": {"enum": ["away", "toward", "unclear"]},
            "printed_view": {"enum": ["N", "NE", "E", "SE", "S", "SW", "W", "NW", "none"]},
            "printed_carriageway": {"enum": ["N", "S", "E", "W", "none"]},
            "sun": {"enum": ["ahead", "behind", "unclear"]},
            "confidence": {"enum": ["high", "low"]},
        }}}},
}


def label(name):
    for pattern in LABELS:
        m = pattern.search(name)
        if m:
            word = m[1].lower()
            short = "".join(part[0] for part in re.findall(r"north|south|east|west", word)) or word
            return FACINGS.get(short)
    return None


def snapshot(cam, folder):
    path = os.path.join(folder, cam["id"] + ".img")
    if not os.path.exists(path):
        try:
            req = urllib.request.Request(cam["snapshotURL"], headers={"User-Agent": USER_AGENT})
            with urllib.request.urlopen(req, timeout=30) as resp:
                data = resp.read()
        except OSError as exc:
            print(f"  {cam['id']}: {exc}", file=sys.stderr)
            return None
        with open(path, "wb") as f:
            f.write(data)
    with open(path, "rb") as f:
        data = f.read()
    kind = "image/png" if data[:4] == b"\x89PNG" else "image/jpeg" if data[:2] == b"\xff\xd8" else None
    return (kind, base64.b64encode(data).decode()) if kind else None


def ask(batch, model):
    """batch: [(camera id, (media type, base64))] -> ({camera id: answer}, cost)"""
    content = [{"type": "text", "text": PROMPT}]
    for n, (_, (kind, data)) in enumerate(batch, 1):
        content += [{"type": "text", "text": f"Snapshot {n}:"},
                    {"type": "image", "source": {"type": "base64", "media_type": kind, "data": data}}]
    message = json.dumps({"type": "user", "message": {"role": "user", "content": content}})
    run = subprocess.run(
        ["claude", "-p", "--model", model, "--tools", "", "--strict-mcp-config", "--setting-sources", "",
         "--no-session-persistence", "--input-format", "stream-json", "--output-format", "stream-json",
         "--verbose", "--system-prompt", "You read traffic camera pictures carefully.",
         "--json-schema", json.dumps(SCHEMA)],
        input=message + "\n", capture_output=True, text=True, timeout=600)
    for line in run.stdout.splitlines():
        event = json.loads(line)
        if event.get("type") == "result":
            if event.get("is_error") or not event.get("structured_output"):
                raise RuntimeError(str(event.get("result"))[:300])
            answers = {a["number"]: a for a in event["structured_output"]["images"]}
            return ({cid: answers[n] for n, (cid, _) in enumerate(batch, 1) if n in answers},
                    event.get("total_cost_usd") or 0)
    raise RuntimeError(run.stderr[-300:] or "no result from claude")


def classify(cams, work, model):
    folder = os.path.join(work, "snapshots")
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(work, "views.json")
    views = json.load(open(path)) if os.path.exists(path) else {}
    todo = [c for c in cams if c["id"] not in views]
    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        images = [(c["id"], img) for c, img in zip(todo, pool.map(lambda c: snapshot(c, folder), todo)) if img]
        batches = [images[i:i + IMAGES_PER_CALL] for i in range(0, len(images), IMAGES_PER_CALL)]
        cost, jobs = 0, [pool.submit(ask, b, model) for b in batches]
        for n, job in enumerate(concurrent.futures.as_completed(jobs), 1):
            try:
                answers, spent = job.result()
            except Exception as exc:  # leave these for the next run
                print(f"  batch failed: {exc}", file=sys.stderr)
                continue
            views.update(answers)
            cost += spent
            with open(path, "w") as f:
                json.dump(views, f, indent=0)
            print(f"  {n}/{len(jobs)} calls, API-equivalent cost ${cost:.2f}", file=sys.stderr)
    return views


def facing(side, view):
    """(bearing or None, reason)"""
    if not view:
        return None, "no snapshot"
    if view["view"] != "along":
        return None, view["view"]
    if view["near_lanes"] == "unclear" or view["confidence"] == "low":
        return None, "lanes unclear"
    if view["near_traffic"] != "unclear" and (view["near_traffic"] == "away") != (view["near_lanes"] == "right"):
        return None, "lanes and vehicles disagree"
    if view["printed_carriageway"] != "none" and angle(side["bearing"], BEARINGS[view["printed_carriageway"]]) > 120:
        return None, "picture names the other side"
    return (side["bearing"] if view["near_lanes"] == "right" else (side["bearing"] + 180) % 360), "answered"


def sun_position(lat, lon, when):
    """(degrees from north, degrees above the horizon), good to about a degree; when is a Unix time."""
    days = when / 86400 + 2440587.5 - 2451545
    g = math.radians(357.529 + 0.98560028 * days)
    ecliptic = math.radians(280.459 + 0.98564736 * days + 1.915 * math.sin(g) + 0.02 * math.sin(2 * g))
    tilt = math.radians(23.439)
    ra = math.atan2(math.cos(tilt) * math.sin(ecliptic), math.cos(ecliptic))
    dec = math.asin(math.sin(tilt) * math.sin(ecliptic))
    hour = math.radians((280.46062 + 360.98564737 * days + lon) % 360) - ra
    phi = math.radians(lat)
    height = math.asin(math.sin(phi) * math.sin(dec) + math.cos(phi) * math.cos(dec) * math.cos(hour))
    azimuth = math.degrees(math.atan2(-math.sin(hour), math.tan(dec) * math.cos(phi) - math.sin(phi) * math.cos(hour))) % 360
    return azimuth, math.degrees(height)


def report_checks(results, sides, views, work):
    """Checks that don't use the map lookup or the camera's name."""
    printed = [(c, views[c["id"]]["printed_carriageway"]) for c, _, _ in results
               if views.get(c["id"], {}).get("printed_carriageway", "none") != "none"]
    bad = [(c, p) for c, p in printed if angle(sides[c["id"]]["bearing"], BEARINGS[p]) > 120]
    print(f"  side matches the carriageway printed on the picture: {len(printed) - len(bad)}/{len(printed)}")
    for c, p in bad:
        print(f"    MISMATCH {c['id']} | {c['name']} | printed {p} | {sides[c['id']]}")
    good = total = 0
    for c, bearing, _ in results:
        sun = views.get(c["id"], {}).get("sun", "unclear")
        if bearing is None or sun == "unclear":
            continue
        taken = os.path.getmtime(os.path.join(work, "snapshots", c["id"] + ".img"))
        azimuth, height = sun_position(c["lat"], c["lon"], taken)
        if height <= 0:
            continue
        off = angle(bearing, azimuth)
        if 60 < off < 120:  # sun to the side: says nothing either way
            continue
        total += 1
        if (off <= 60) == (sun == "ahead"):
            good += 1
        else:
            print(f"    SUN DISAGREES {c['id']} | {c['name']} | facing {bearing}, sun {sun} (off {off:.0f}) | {views[c['id']]}")
    print(f"  facing matches the sun: {good}/{total}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--catalog", default="catalog/cameras.json")
    ap.add_argument("--work", required=True)
    ap.add_argument("--model", default="claude-opus-5-6")
    ap.add_argument("--score", action="store_true")
    ap.add_argument("--sample", type=int, metavar="N")
    ap.add_argument("--limit", type=int, default=150, help="most cameras per source when scoring")
    args = ap.parse_args()
    if args.score == bool(args.sample):
        ap.error("give --score or --sample N")
    with open(args.catalog) as f:
        cameras = [c for c in json.load(f)["cameras"] if c["snapshotURL"]]
    with open(os.path.join(args.work, "sides.json")) as f:
        sides = json.load(f)
    clear = [c for c in cameras if sides[c["id"]]["status"] == "clear"]
    rng = random.Random(1)

    if args.sample:
        pool = [c for c in clear if label(c["name"]) is None and c["source"] != "illinois"]
        chosen = rng.sample(pool, min(args.sample, len(pool)))
    else:
        # A label across the road's axis is a view of the cross street, not of this road.
        pool = [c for c in clear if (f := label(c["name"])) is not None
                and min(angle(f, sides[c["id"]]["bearing"]), 180 - angle(f, sides[c["id"]]["bearing"])) <= 50]
        chosen = []
        for source in sorted({c["source"] for c in pool}):
            mine = [c for c in pool if c["source"] == source]
            chosen += rng.sample(mine, min(args.limit, len(mine)))
            print(f"{source}: {len(mine)} labeled cameras with a clear side")

    views = classify(chosen, args.work, args.model)
    for source in sorted({c["source"] for c in chosen}):
        mine = [c for c in chosen if c["source"] == source]
        results = [(c, *facing(sides[c["id"]], views.get(c["id"]))) for c in mine]
        print(f"\n{source}: {len(mine)} cameras")
        for reason, count in collections.Counter(r for _, _, r in results).most_common():
            print(f"  {reason:30}{count:4}")
        report_checks(results, sides, views, args.work)
        if args.score:
            answered = [(c, b) for c, b, _ in results if b is not None]
            wrong = [(c, b) for c, b in answered if angle(b, label(c["name"])) > 90]
            print(f"  correct: {len(answered) - len(wrong)}/{len(answered)}")
            for c, b in wrong:
                printed = views[c["id"]]["printed_view"]
                if printed != "none" and angle(FACINGS[printed.lower()], label(c["name"])) > 90:
                    print("    the picture's own text contradicts this camera's name:")
                print(f"    WRONG {c['id']} | {c['name']} | got {b} | {sides[c['id']]} | {views[c['id']]}")


if __name__ == "__main__":
    main()
