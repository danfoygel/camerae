#!/usr/bin/env python3
"""Which side of the road is each camera's pole on?

For every camera with a highway number, finds that highway's nearest line in OpenStreetMap
and works out which way the traffic beside the pole travels. Divided highways are two one-way
lines in OSM, drawn in the direction of travel, so the nearest line gives it. Undivided roads
are one line down the middle; there, being left or right of it decides (traffic keeps right).

A camera's side is "clear" only when a few meters of error in its coordinates couldn't change
the answer; otherwise the status says why not. update_facings.py uses this every day; run on its own, it
reports how many cameras have a clear side.

Usage: python3 tools/camera_side.py --work DIR [--catalog catalog/cameras.json]
Writes DIR/sides.json. OSM answers are cached in DIR/osm. If the server
refuses, the run stops asking and finishes from the cache; run it again later for the rest.
"""

import argparse
import collections
import hashlib
import json
import math
import os
import re
import sys
import time
import urllib.parse
import urllib.request

OVERPASS = "https://overpass-api.de/api/interpreter"
USER_AGENT = "camerae-camera-direction/0.1"
SEARCH_M = 80
BATCH = 120
PAUSE_S = 20          # the public server is shared, and refuses clients that hurry
CLASSES = "motorway|trunk|primary|secondary"

MAX_OFFSET_M = 45     # farther than this, the pole may belong to another road
ON_ROAD_M = 4         # this close to a line: an overpass, or coordinates snapped to the road
MIN_CENTER_M = 7      # on an undivided road, how far from the center line the pole must be
MIN_MARGIN_M = 6      # how much nearer the near carriageway must be than the far one

BEARINGS = {"N": 0, "E": 90, "S": 180, "W": 270}
REF = re.compile(r"\b(?:I|US|SR|CA|NV|IL|Hwy|CC)[- ]?(\d{1,3})(?!\d)", re.IGNORECASE)
BARE_REF = re.compile(r"^(\d{1,3}) [NSEW]B\b")
# The carriageway a name states: "I-15 SB", "Northbound", Caltrans D4's ": N101 at ...".
CARRIAGEWAY = re.compile(r"\b([NSEW])B\b|\b(north|south|east|west)bound\b|: ([NSEW])\d{1,3}\b", re.IGNORECASE)


def angle(a, b):
    return abs((a - b + 180) % 360 - 180)


def highway_numbers(cam):
    text = cam.get("road") or ""
    numbers = {int(n) for n in REF.findall(text)}
    bare = BARE_REF.match(text)
    if bare:
        numbers.add(int(bare[1]))
    return numbers


def stated_carriageway(cam):
    """N, S, E or W when the name says which carriageway, unless it is about a ramp or exit."""
    if re.search(r"ramp|exit|\boff\b|\bon\b", cam["name"], re.IGNORECASE):
        return None
    found = {next(g for g in m.groups() if g)[0].upper() for m in CARRIAGEWAY.finditer(cam["name"])}
    return found.pop() if len(found) == 1 else None


class NotCached(Exception):
    pass


def overpass(query, cache_dir, offline):
    path = os.path.join(cache_dir, hashlib.sha1(query.encode()).hexdigest() + ".json")
    if os.path.exists(path):
        with open(path) as f:
            return json.load(f)
    if offline:
        raise NotCached
    body = urllib.parse.urlencode({"data": query}).encode()
    req = urllib.request.Request(OVERPASS, data=body, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=180) as resp:
        data = json.load(resp)
    if data.get("remark"):  # a timeout inside Overpass still answers 200
        raise ValueError(data["remark"])
    with open(path, "w") as f:
        json.dump(data, f)
    time.sleep(PAUSE_S)
    return data


def ways_near(cams, cache_dir, offline=False):
    """The numbered highways within SEARCH_M of any of these cameras."""
    points = sorted({(c["lat"], c["lon"]) for c in cams})
    around = "".join(f'way(around:{SEARCH_M},{lat},{lon})[highway~"^({CLASSES})$"][ref];' for lat, lon in points)
    return overpass(f"[out:json][timeout:150];({around});out tags geom;", cache_dir, offline)["elements"]


def nearest_segment(cam, geometry):
    """(distance m, bearing, whether the camera is right of the line) for one way."""
    kx, ky = 111_320 * math.cos(math.radians(cam["lat"])), 110_540
    pts = [((p["lon"] - cam["lon"]) * kx, (p["lat"] - cam["lat"]) * ky) for p in geometry]
    best = None
    for (ax, ay), (bx, by) in zip(pts, pts[1:]):
        dx, dy = bx - ax, by - ay
        length2 = dx * dx + dy * dy
        if not length2:
            continue
        t = max(0, min(1, -(ax * dx + ay * dy) / length2))
        d = math.hypot(ax + t * dx, ay + t * dy)
        if best is None or d < best[0]:
            best = (d, math.degrees(math.atan2(dx, dy)) % 360, dy * ax - dx * ay < 0)
    return best


def decimals(value):
    text = repr(value)
    return len(text.split(".")[1]) if "." in text else 0


def find_side(cam, ways):
    numbers = highway_numbers(cam)
    hits = []
    for way in ways:
        tags = way["tags"]
        if not numbers & {int(n) for n in re.findall(r"\d+", tags.get("ref", ""))}:
            continue
        seg = nearest_segment(cam, way["geometry"])
        if seg and seg[0] <= SEARCH_M:
            d, bearing, right = seg
            oneway = tags.get("oneway")
            if oneway == "-1":  # one-way against the direction the line is drawn
                bearing, right, oneway = (bearing + 180) % 360, not right, "yes"
            hits.append((d, bearing, right, oneway or ""))
    if not hits:
        return {"status": "no road found"}
    d, bearing, right, oneway = min(hits)
    divided = oneway == "yes" or oneway == "reversible"
    result = {"distance": round(d, 1), "divided": divided}
    if divided:
        result["bearing"] = round(bearing)
        far = [h[0] for h in hits if angle(h[1], bearing) > 120]
        result["margin"] = round(min(far) - d, 1) if far else None
        in_median = not right and bool(far)
    else:
        result["bearing"] = round(bearing if right else (bearing + 180) % 360)
        result["margin"] = round(2 * d, 1)
        in_median = False

    stated = stated_carriageway(cam)
    # Both, because a precise coordinate can end in zeros that JSON drops.
    if max(decimals(cam["lat"]), decimals(cam["lon"])) < 4:
        status = "coarse coordinates"
    elif oneway == "reversible":
        status = "reversible lanes"
    elif d > MAX_OFFSET_M:
        status = "too far from road"
    elif d < ON_ROAD_M:
        status = "on the road line"
    elif in_median:
        status = "in the median"
    elif result["margin"] is not None and result["margin"] < MIN_MARGIN_M:
        status = "carriageways too close"
    elif not divided and d < MIN_CENTER_M:
        status = "near the center line"
    elif stated and angle(result["bearing"], BEARINGS[stated]) > 120:
        # Signed directions can be 90 degrees or so off the compass, so allow for that.
        status = "name says the other side"
    else:
        status = "clear"
    return {"status": status, **result}


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--catalog", default="catalog/cameras.json")
    ap.add_argument("--work", required=True)
    ap.add_argument("--offline", action="store_true", help="use only cached OSM answers")
    args = ap.parse_args()
    offline = args.offline
    cache = os.path.join(args.work, "osm")
    os.makedirs(cache, exist_ok=True)
    with open(args.catalog) as f:
        cameras = json.load(f)["cameras"]

    sides = {c["id"]: {"status": "no highway number"} for c in cameras}
    sides.update({c["id"]: {"status": "not looked up"} for c in cameras if highway_numbers(c)})
    todo = sorted((c for c in cameras if highway_numbers(c)), key=lambda c: (c["source"], round(c["lat"], 1), c["lon"], c["id"]))
    batches = [todo[i:i + BATCH] for i in range(0, len(todo), BATCH)]
    for n, batch in enumerate(batches, 1):
        try:
            ways = ways_near(batch, cache, offline)
        except NotCached:
            continue
        except (OSError, ValueError) as exc:
            # Refused or overloaded: stop asking, and use the cache for the rest. Run again later.
            print(f"overpass: {exc}; using only cached answers from here", file=sys.stderr)
            offline = True
            continue
        for cam in batch:
            sides[cam["id"]] = find_side(cam, ways)
        print(f"batch {n}/{len(batches)}: {len(ways)} ways", file=sys.stderr)
    with open(os.path.join(args.work, "sides.json"), "w") as f:
        json.dump(sides, f, indent=0)

    for source in sorted({c["source"] for c in cameras}):
        mine = [c for c in cameras if c["source"] == source]
        print(f"\n{source}: {len(mine)} cameras")
        for status, count in collections.Counter(sides[c["id"]]["status"] for c in mine).most_common():
            stated = [(sides[c["id"]]["bearing"], BEARINGS[s]) for c in mine
                      if sides[c["id"]]["status"] == status and "bearing" in sides[c["id"]]
                      and (s := stated_carriageway(c))]
            agree = sum(angle(a, b) < 90 for a, b in stated)
            check = f"   agrees with the name on {agree}/{len(stated)}" if stated else ""
            print(f"  {status:24}{count:5}  {count / len(mine):4.0%}{check}")


if __name__ == "__main__":
    main()
