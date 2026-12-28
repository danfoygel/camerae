#!/usr/bin/env python3
"""Build the normalized camera catalog the app ships with.

Pulls every camera from each source adapter, normalizes it into one schema and
writes catalog/cameras.json. Run it on a schedule (cron, GitHub Actions) and
publish the output; the app needs no server of its own.

Sources:
  caltrans  Caltrans CWWP2 CCTV status feeds, one JSON per district (keyless).
  nevada    NVroads (IBI/Arcadis 511). Uses the official keyed API when
            NV511_API_KEY is set, otherwise the public list endpoint that
            backs nvroads.com/list/cameras (undocumented; dev use only).
  illinois  IDOT's "Illinois Gateway Traffic Cameras" ArcGIS layer (keyless,
            CC BY-SA 2.0): IDOT, the Tollway, and Lake, DuPage and Kane
            counties, snapshots only.

Usage: python3 tools/build_catalog.py [--out catalog/cameras.json] [--only caltrans,nevada,illinois]
           [--stream-health FILE --stream-check-minutes N] [--fallback PUBLISHED] [--facings FILE]

A full stream check takes over an hour from GitHub's runners, so the scheduled build passes
--stream-health and a time budget: each run probes the streams checked longest ago, and the
file carries every stream's last result forward. With that file, a stream loses its video only
once two runs have found it dead; without it there's no other run to compare, so one is enough.

--facings names the record tools/update_facings.py keeps of which way cameras look. A camera
with a settled facing gets it as `facing`, degrees from north; the others have no such key.

When a whole source fails (an error, or no cameras at all), --fallback names the last
published catalog and that source's cameras are copied from it, so one blocked feed doesn't
stop the rest of the catalog from updating. In GitHub Actions this also leaves a warning on
the run. Caltrans fails district by district, so a district whose feed fails (or yields no
cameras) keeps its own published cameras the same way.
"""

import argparse
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request
from datetime import datetime, timezone

CATALOG_VERSION = 1
USER_AGENT = "camerae-catalog/0.1 (+https://github.com/; route traffic camera viewer)"
CALTRANS_DISTRICTS = range(1, 13)
NV_BASE = "https://www.nvroads.com"
NV_PAGE_SIZE = 100  # the list endpoint caps pages at 100 rows
IL_LAYER = ("https://services2.arcgis.com/aIrBD8yn1TDTEXoz/arcgis/rest/services/"
            "TrafficCamerasTM_Public/FeatureServer/0")
IL_PAGE_SIZE = 1000  # the layer's maxRecordCount
POLITE_DELAY_S = 1.0

# Each name reads as a state and its agency: the app lists them as its coverage.
SOURCES = {
    "caltrans": {
        "name": "California (Caltrans)",
        "attribution": "Camera imagery courtesy of Caltrans",
        "infoURL": "https://cwwp2.dot.ca.gov/",
    },
    "nevada": {
        "name": "Nevada (NDOT)",
        "attribution": "Camera imagery courtesy of NDOT / nvroads.com",
        "infoURL": "https://www.nvroads.com/",
    },
    "illinois": {
        "name": "Illinois (IDOT)",
        "attribution": "Camera imagery courtesy of IDOT, the Illinois Tollway, and Lake, DuPage and Kane "
                       "counties via Travel Midwest (CC BY-SA 2.0)",
        "infoURL": "https://www.travelmidwest.com/",
    },
}


def fetch_json(url):
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        return json.load(resp)


def clean_url(url):
    """Return an https URL or None. Repairs the odd truncated scheme in the feeds."""
    if not url:
        return None
    url = url.strip()
    if url.startswith("ttps://"):
        url = "h" + url
    if url.startswith("http://"):
        url = "https://" + url[len("http://"):]
    return url if url.startswith("https://") else None


def to_float(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


COMPASS = {"north": "N", "south": "S", "east": "E", "west": "W"}


# --- Caltrans --------------------------------------------------------------

def caltrans_cameras(published=()):
    """Every district's cameras. A district that fails keeps its cameras from `published`,
    Caltrans's part of the last published catalog, so it doesn't leave a hole in coverage."""
    cameras = []
    for d in CALTRANS_DISTRICTS:
        url = f"https://cwwp2.dot.ca.gov/data/d{d}/cctv/cctvStatusD{d:02d}.json"
        try:  # one bad district must not sink the build
            items = fetch_json(url)["data"]
            district = [cam for cam in (caltrans_camera(d, item["cctv"]) for item in items) if cam]
            problem = None if district else "no cameras"
        except Exception as exc:
            district, problem = [], f"{type(exc).__name__}: {exc}"
        if problem:
            district = [cam for cam in published if cam["id"].startswith(f"ca-d{d}-")]
            if district:
                warn(f"caltrans D{d:02d}: {problem}; keeping its {len(district)} cameras "
                     "from the last published catalog")
            else:
                warn(f"caltrans D{d:02d}: {problem}; no published cameras to fall back on")
        else:
            print(f"caltrans D{d:02d}: {len(district)}/{len(items)} in service", file=sys.stderr)
        cameras.extend(district)
        time.sleep(POLITE_DELAY_S)
    return cameras


def caltrans_camera(district, c):
    if c.get("inService") != "true":
        return None
    loc = c["location"]
    lat, lon = to_float(loc.get("latitude")), to_float(loc.get("longitude"))
    if lat is None or lon is None or lat == 0 or lon == 0:
        return None
    image = c.get("imageData", {})
    static = image.get("static", {})
    snapshot = clean_url(static.get("currentImageURL"))
    hls = clean_url(image.get("streamingVideoURL"))
    if not snapshot and not hls:
        return None
    # Caltrans states the refresh in minutes.
    refresh_min = to_float(static.get("currentImageUpdateFrequency")) or 2
    return {
        "id": f"ca-d{district}-{c['index']}",
        "source": "caltrans",
        "name": loc.get("locationName", "").strip(),
        "place": loc.get("nearbyPlace") or None,
        "lat": lat,
        "lon": lon,
        "road": loc.get("route") or None,
        "direction": COMPASS.get((loc.get("direction") or "").lower()),
        "snapshotURL": snapshot,
        "snapshotRefreshSeconds": int(refresh_min * 60),
        "hlsURL": hls,
    }


# --- Nevada ----------------------------------------------------------------

def nevada_cameras():
    key = os.environ.get("NV511_API_KEY")
    rows = nevada_official(key) if key else nevada_list_endpoint()
    print(f"nevada: {len(rows)} cameras", file=sys.stderr)
    return rows


def nevada_official(key):
    """Official IBI 511 API: GET /api/v2/get/cameras?key=&format=json.

    Field names follow the published docs (nvroads.com/help/endpoint/cameras);
    not yet exercised against a real key.
    """
    data = fetch_json(f"{NV_BASE}/api/v2/get/cameras?key={urllib.parse.quote(key)}&format=json")
    cameras = []
    for site in data:
        lat, lon = to_float(site.get("Latitude")), to_float(site.get("Longitude"))
        for view in site.get("Views") or []:
            if (view.get("Status") or "").lower() == "disabled":
                continue
            cameras.append(nevada_record(
                view_id=view.get("Id"),
                name=view.get("Description") or site.get("Location") or site.get("Roadway"),
                road=site.get("Roadway"),
                direction=site.get("Direction"),
                lat=lat, lon=lon,
                snapshot=clean_url(view.get("Url")) or f"{NV_BASE}/map/Cctv/{view.get('Id')}",
                hls=clean_url(view.get("VideoUrl")),
            ))
    return [c for c in cameras if c]


def nevada_list_endpoint():
    cameras, start, total = [], 0, None
    while total is None or start < total:
        query = {
            "columns": [{"data": None, "name": ""}, {"name": "sortOrder", "s": True}],
            "order": [{"column": 1, "dir": "asc"}],
            "start": start,
            "length": NV_PAGE_SIZE,
            "search": {"value": ""},
        }
        params = urllib.parse.urlencode({"query": json.dumps(query), "lang": "en-US"})
        page = fetch_json(f"{NV_BASE}/List/GetData/Cameras?{params}")
        total = page["recordsTotal"]
        if not page["data"]:
            break
        for site in page["data"]:
            lat, lon = parse_wkt_point(site.get("latLng", {}).get("geography", {}).get("wellKnownText"))
            for img in site.get("images") or []:
                if img.get("disabled") or img.get("blocked"):
                    continue
                hls = None
                if not img.get("videoDisabled") and not img.get("isVideoAuthRequired"):
                    hls = clean_url(img.get("videoUrl"))
                cameras.append(nevada_record(
                    view_id=img.get("id"),
                    name=img.get("description") or site.get("roadway"),
                    road=site.get("roadway"),
                    direction=site.get("direction"),
                    lat=lat, lon=lon,
                    snapshot=f"{NV_BASE}{img['imageUrl']}" if img.get("imageUrl") else None,
                    hls=hls,
                ))
        start += NV_PAGE_SIZE
        time.sleep(POLITE_DELAY_S)
    return [c for c in cameras if c]


def nevada_record(view_id, name, road, direction, lat, lon, snapshot, hls):
    if lat is None or lon is None or view_id is None or not (snapshot or hls):
        return None
    return {
        "id": f"nv-{view_id}",
        "source": "nevada",
        "name": (name or "").strip(),
        "place": None,
        "lat": lat,
        "lon": lon,
        # Roadway is free text ("I80 @ East Verdi"); the app parses road refs from it.
        "road": (road or "").strip() or None,
        "direction": COMPASS.get((direction or "").lower().removesuffix("bound")),
        "snapshotURL": snapshot,
        "snapshotRefreshSeconds": 60,  # nvroads serves images with max-age=60
        "hlsURL": hls,
    }


def parse_wkt_point(wkt):
    """'POINT (-119.85 39.48)' -> (lat, lon)."""
    try:
        lon, lat = wkt[wkt.index("(") + 1:wkt.index(")")].split()
        return float(lat), float(lon)
    except (AttributeError, ValueError):
        return None, None


# --- Illinois --------------------------------------------------------------

# Travel Midwest names each snapshot after its agency, county, travel direction and road:
# IL-IDOTD4_4_Knox_WB_US-150_4094752_-9037588_1_W.jpg. Lake County's own images aren't named so.
IL_SNAPSHOT_NAME = re.compile(
    r"^IL-[A-Z0-9]+_\d+_(?P<county>[A-Za-z-]+)_(?P<dir>[NSEW]{1,2})B_(?P<road>.+?)_-?\d+_-?\d+_\d+_[A-Z]+\.jpg$")
# "I-90/94" is the Kennedy and the Dan Ryan, where the two run together.
IL_HIGHWAY = re.compile(r"\b(I|US|IL)[ -]?(\d{1,3})((?:/\d{1,3})*)\b", re.IGNORECASE)
IL_FACING = {"N": "North", "S": "South", "E": "East", "W": "West",
             "NE": "Northeast", "NW": "Northwest", "SE": "Southeast", "SW": "Southwest"}


def illinois_cameras():
    rows, offset = [], 0
    while True:
        params = urllib.parse.urlencode({
            "where": "1=1", "outFields": "*", "outSR": 4326, "orderByFields": "OBJECTID",
            "resultOffset": offset, "resultRecordCount": IL_PAGE_SIZE, "f": "json",
        })
        page = fetch_json(f"{IL_LAYER}/query?{params}")
        if "error" in page:
            raise RuntimeError(page["error"].get("message"))
        features = page.get("features") or []
        rows.extend(f["attributes"] for f in features)
        if len(features) < IL_PAGE_SIZE:
            break
        offset += IL_PAGE_SIZE
        time.sleep(POLITE_DELAY_S)
    cameras = [c for c in map(illinois_camera, rows) if c]
    print(f"illinois: {len(cameras)}/{len(rows)} views", file=sys.stderr)
    return cameras


def illinois_camera(row):
    query = urllib.parse.parse_qs(urllib.parse.urlparse(row.get("ImgPath") or "").query)
    camera_id = (query.get("id") or [""])[0]
    # The layer also carries a few Iowa DOT cameras on the Mississippi crossings.
    if not camera_id.startswith("IL-") or row.get("TooOld") == "true":
        return None
    lat, lon = to_float(row.get("y")), to_float(row.get("x"))
    snapshot = clean_url(row.get("SnapShot"))
    if lat is None or lon is None or not snapshot:
        return None

    location = (row.get("CameraLocation") or "").strip()
    facing = (row.get("CameraDirection") or "").upper()
    parts = IL_SNAPSHOT_NAME.match(snapshot.rsplit("/", 1)[-1])

    # The app reads I- and US- routes but not IL-, so state routes are spelled SR- in `road`.
    # The snapshot's road and the highways the location names both go in: they mostly agree,
    # and where they don't, the camera is usually on one looking at the other.
    refs, street, filename_highway = [], None, None
    if parts:
        highway = IL_HIGHWAY.match(parts["road"])
        if highway:
            filename_highway = f"{highway[1].upper()}-{int(highway[2])}"
            refs.extend(illinois_refs(highway))
        else:
            street = parts["road"].replace("-", " ")
    for highway in IL_HIGHWAY.finditer(location):
        refs.extend(ref for ref in illinois_refs(highway) if ref not in refs)

    # Chicago expressway cameras are named for the cross street alone ("Nordic").
    name = location or filename_highway or camera_id
    if filename_highway and not IL_HIGHWAY.search(location):
        name = f"{filename_highway} : {location}" if location else filename_highway
    if facing in IL_FACING:
        name += f" - Looking {IL_FACING[facing]}"

    if parts:
        place = parts["county"].replace("-", " ") + " County"
    else:
        place = "Lake County" if camera_id.startswith("IL-LAKECOUNTY") else None
    view_id = re.sub(r"[^A-Za-z0-9]+", "-", camera_id[len("IL-"):]).strip("-")
    return {
        "id": f"il-{view_id}" + (f"-{facing}" if facing in IL_FACING else ""),
        "source": "illinois",
        "name": name,
        "place": place,
        "lat": lat,
        "lon": lon,
        "road": ", ".join(refs) or street,
        # The road's travel direction; the camera's own facing is in the name.
        "direction": parts["dir"] if parts and len(parts["dir"]) == 1 else None,
        "snapshotURL": snapshot,
        "snapshotRefreshSeconds": 300,  # images are typically 5 to 15 minutes old
        "hlsURL": None,
    }


def illinois_refs(highway):
    prefix = highway[1].upper()
    prefix = "SR" if prefix == "IL" else prefix
    numbers = [highway[2]] + [n for n in highway[3].split("/") if n]
    return [f"{prefix}-{int(n)}" for n in numbers]


# --- main ------------------------------------------------------------------

def warn(message):
    """Print to stderr, and as a warning annotation on the run when in GitHub Actions."""
    print(message, file=sys.stderr)
    if os.environ.get("GITHUB_ACTIONS") == "true":
        print(f"::warning::{message}")


def load_fallback(path):
    """The previously published catalog's cameras, grouped by source; {} if unusable."""
    if not path or not os.path.exists(path):
        return {}
    with open(path) as f:
        catalog = json.load(f)
    if catalog.get("version") != CATALOG_VERSION:
        warn(f"fallback: {path} is catalog version {catalog.get('version')}, not {CATALOG_VERSION}; ignoring it")
        return {}
    by_source = {}
    for cam in catalog["cameras"]:
        by_source.setdefault(cam["source"], []).append(cam)
    return by_source


def fetch_source(source_id, fallback):
    """One source's cameras, or its last published ones if it fails outright."""
    published = fallback.get(source_id, [])
    try:
        # Caltrans also falls back district by district.
        args = (published,) if source_id == "caltrans" else ()
        cameras = ADAPTERS[source_id](*args)
        problem = None if cameras else "no cameras"
    except Exception as exc:
        cameras, problem = [], f"{type(exc).__name__}: {exc}"
    if not problem:
        return cameras
    if published:
        warn(f"{source_id}: {problem}; keeping its {len(published)} cameras from the last published catalog")
    else:
        warn(f"{source_id}: {problem}; no published cameras to fall back on")
    return published


def add_facings(cameras, facings):
    """Set `facing` on cameras whose facing is settled, and clear it on the rest: ones copied
    from the published catalog may carry an old one."""
    for cam in cameras:
        cam.pop("facing", None)
        entry = facings.get(cam["id"])
        if entry and "facing" in entry and (entry["lat"], entry["lon"]) == (cam["lat"], cam["lon"]):
            cam["facing"] = entry["facing"]
    print(f"facings: {sum('facing' in c for c in cameras)} cameras", file=sys.stderr)


ADAPTERS = {"caltrans": caltrans_cameras, "nevada": nevada_cameras, "illinois": illinois_cameras}

STREAM_CHECK_WORKERS = 3

# 403 is deliberately absent: Caltrans's Wowza hosts answer 403 when busy.
DEAD_STATUSES = {404, 410}

# Caltrans's Wowza hosts take ~8.5 s to answer 404 for a missing stream, so the confirm
# probe must wait longer than that or every dead stream looks like a timeout.
CONFIRM_TIMEOUT_S = 15

# Runs that must find a stream dead before it loses its video: a host in maintenance can answer
# 404 for every stream it has, and a dropped stream isn't rechecked for about a week.
DEAD_RUNS = 2


def answers_ok(url):
    """First-pass probe: True only for a quick, clean 200. Anything else is a suspect."""
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(req, timeout=8):
            return True
    except Exception:
        return False


def confirm(url):
    """Slower second probe: "live" for a 200, "dead" for a 404/410, and None for timeouts and
    other errors, which settle nothing, since a false "dead" hides a working camera."""
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(req, timeout=CONFIRM_TIMEOUT_S):
            return "live"
    except urllib.error.HTTPError as exc:
        return "dead" if exc.code in DEAD_STATUSES else None
    except Exception:
        return None


def probe(url):
    """Whether a stream is "live" or "dead", or None when its answer settles nothing. A quick probe settles most
    streams; anything but a clean 200 gets the slower confirm probe."""
    return "live" if answers_ok(url) else confirm(url)


def record_probe(entry, result, now, dead_runs):
    """A stream's new health entry, from its last one ({} if it has none) and a probe's result.
    Only a 200 clears its dead results, and only `dead_runs` of them make it dead. An entry from
    before they were counted has none, and keeps its verdict until a 200."""
    found_dead, dead = entry.get("deadRuns", 0), entry.get("dead", False)
    if result == "live":
        found_dead, dead = 0, False
    elif result == "dead":
        found_dead += 1
        dead = dead or found_dead >= dead_runs
    return {"checked": now, "dead": dead, "deadRuns": found_dead}


def unconfirmed(entry):
    """True for a stream found dead, but in too few runs to lose its video yet."""
    return entry.get("deadRuns", 0) > 0 and not entry["dead"]


def drop_dead_streams(cameras, health, minutes=None, dead_runs=DEAD_RUNS):
    """Clear hlsURL on cameras whose playlist is gone, so the app shows their snapshot
    instead of waiting on a stream that will never start. Feeds keep listing dead streams
    (e.g. Caltrans D7 returns 404 for some 'in service' cameras).

    `health` maps each stream URL to {"checked": iso, "dead": bool, "deadRuns": n}, and is
    updated in place. `deadRuns` counts the runs that found it dead since it last answered; at
    `dead_runs` the stream is dead. Unconfirmed ones, with fewer, go first, so the next run settles
    them; then streams never checked, then the ones checked longest ago. With `minutes`, no new probe
    starts after that budget, and the rest keep their last result."""
    from concurrent.futures import ThreadPoolExecutor

    with_video = [c for c in cameras if c["hlsURL"]]
    urls = list(dict.fromkeys(c["hlsURL"] for c in with_video))
    for url in set(health) - set(urls):
        del health[url]  # the stream left the catalog
    urls.sort(key=lambda u: (not unconfirmed(health[u]), health[u]["checked"]) if u in health else (True, ""))

    deadline = time.monotonic() + minutes * 60 if minutes else None

    def check(url):
        if deadline and time.monotonic() > deadline:
            return False, None
        return True, probe(url)

    with ThreadPoolExecutor(max_workers=STREAM_CHECK_WORKERS) as pool:
        results = list(pool.map(check, urls))
    now = datetime.now(timezone.utc).isoformat(timespec="seconds")
    probed = [(url, result) for url, (tried, result) in zip(urls, results) if tried]
    for url, result in probed:
        health[url] = record_probe(health.get(url, {}), result, now, dead_runs)

    for cam in with_video:
        if health.get(cam["hlsURL"], {}).get("dead"):
            cam["hlsURL"] = None
    unchecked = sum(1 for u in urls if u not in health)
    print(f"stream check: probed {len(probed)} of {len(urls)} streams, {sum(r == 'dead' for _, r in probed)} found dead; "
          f"{sum(1 for h in health.values() if h['dead'])} dead in all, "
          f"{sum(1 for h in health.values() if unconfirmed(h))} to confirm next run, {unchecked} never checked", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", default=os.path.join(os.path.dirname(__file__), "..", "catalog", "cameras.json"))
    parser.add_argument("--only", help="comma-separated source ids")
    parser.add_argument("--skip-stream-check", action="store_true",
                        help="don't probe each HLS playlist (faster, but keeps dead streams)")
    parser.add_argument("--stream-health", metavar="FILE",
                        help="read and update each stream's last check result in FILE")
    parser.add_argument("--stream-check-minutes", type=float, metavar="N",
                        help="start no new stream probe after N minutes")
    parser.add_argument("--fallback", metavar="PUBLISHED",
                        help="the last published catalog, to copy a failed source's or district's cameras from")
    parser.add_argument("--facings", metavar="FILE",
                        help="which way cameras look, as recorded by update_facings.py")
    args = parser.parse_args()

    wanted = args.only.split(",") if args.only else list(ADAPTERS)
    fallback = load_fallback(args.fallback)
    cameras = []
    for source_id in wanted:
        cameras.extend(fetch_source(source_id, fallback))

    # Drop exact duplicate streams (the same feed listed twice).
    seen, unique = set(), []
    for cam in cameras:
        key = cam["hlsURL"] or cam["snapshotURL"]
        if key in seen:
            continue
        seen.add(key)
        unique.append(cam)

    if not args.skip_stream_check:
        health = {}
        if args.stream_health and os.path.exists(args.stream_health):
            with open(args.stream_health) as f:
                health = json.load(f)
        drop_dead_streams(unique, health, args.stream_check_minutes, DEAD_RUNS if args.stream_health else 1)
        if args.stream_health:
            with open(args.stream_health, "w") as f:
                json.dump(health, f, indent=0, sort_keys=True)

    facings = {}
    if args.facings and os.path.exists(args.facings):
        with open(args.facings) as f:
            facings = json.load(f)
    add_facings(unique, facings)

    catalog = {
        "version": CATALOG_VERSION,
        "generatedAt": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "sources": [{"id": s, **SOURCES[s]} for s in wanted],
        "cameras": unique,
    }
    out = os.path.abspath(args.out)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w") as f:
        json.dump(catalog, f, separators=(",", ":"))
    with_video = sum(1 for c in unique if c["hlsURL"])
    print(f"wrote {len(unique)} cameras ({with_video} with live video) to {out}", file=sys.stderr)


if __name__ == "__main__":
    main()
