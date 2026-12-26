"""Estimate traffic speed from vehicle boxes, using vehicle size as the only ruler.

    python estimate.py DETECTIONS.npz [DETECTIONS.npz ...]

Nobody measures anything at the camera. Every car is modelled as a typical-size car on a flat
road, pointing the way it drives. We search for the camera (zoom, tilt, roll, height) that makes
those cars project to boxes of the sizes the detector saw all over the image. That camera turns
pixels into metres, and the video's timestamps turn metres into speed.
"""
import sys
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np
from scipy.optimize import least_squares, linear_sum_assignment

# Typical US passenger vehicle (cars, SUVs, pickups together), metres. Speeds scale with these.
# Height was chosen from 1.6-1.9 by comparing nine cameras with their lane dashes; see README.md.
CAR = np.array([4.8, 1.88, 1.70])  # length, width, height


def car_shape():
    """Outline points as fractions of length (+ is forward), width and height.

    A plain cuboid won't do: a real roof is shorter than the car and set back from both bumpers, so
    from above and behind a cuboid looks too tall, and the road then comes out too long.
    """
    points = []
    for side in (-1, 1):
        for end in (-1, 1):
            points.append((0.30 * end, 0.48 * side, 0.0))              # tyres
            for up in (0.12, 0.58):                                    # bumpers to beltline
                points += [(0.50 * end, 0.33 * side, up), (0.44 * end, 0.50 * side, up)]
        points += [(-0.33, 0.36 * side, 1.0), (0.10, 0.36 * side, 1.0)]  # roof
    return np.array(points)


SHAPE = car_shape()
STEADY = 1.0  # weight on cars holding their speed as they cross the view
CAR_CLASS = 3
MPH = 2.23694

MIN_BOX = 18              # px; smaller boxes are mostly rounding error
JAM = 35 / MPH            # below this, cars brake and stop, so don't expect steady speeds
FEWEST = 8                # below this many cars there is nothing to fit
FEWEST_ONE_WAY = 5        # below this many cars a direction gets no speed

# Each check halves the confidence at its limit, costs little well inside it, and more beyond it.
MIN_TRACKS = 25           # cars in all; fewer can't average out the mix of models
MIN_ONE_WAY = 10          # cars in one direction, for its own median
MAX_SPREAD = 0.15         # change in speed from resampling the cars
MAX_ANGLE_RISK = 0.20     # change in speed if cars were 5% taller or shorter
MIN_TILT = np.radians(4)  # flatter views badly foreshorten distance along the road
MAX_MISFIT = 0.20         # difference between boxes and the car model (log units)
MAX_SPEED = 90 / MPH      # no freeway flows faster than this
MAX_DRIFT = 0.10          # cars seeming to speed up or slow down as they cross
MAX_SHIFT = 6             # px of camera movement during the clip
HIGH_CONFIDENCE, LOW_CONFIDENCE = 0.5, 0.2


# ---------------------------------------------------------------- camera model

def rays(params, u, v, size):
    """World directions (x right, y ahead, z up) through square pixels u, v."""
    f, tilt, roll = np.exp(params[0]) * size[0], params[1], params[2]
    x, y = (u - size[0] / 2) / f, (v - size[1] / 2) / f
    x, y = np.cos(roll) * x - np.sin(roll) * y, np.sin(roll) * x + np.cos(roll) * y
    return x, np.cos(tilt) - y * np.sin(tilt), -np.sin(tilt) - y * np.cos(tilt)


def to_ground(params, u, v, size):
    """Pixel to road position in metres. Pixels at or above the horizon land far away."""
    x, y, z = rays(params, u, v, size)
    distance = np.exp(params[3]) / np.maximum(-z, 1e-3)
    return x * distance, y * distance


def to_image(params, x, y, z, size):
    f, tilt, roll = np.exp(params[0]) * size[0], params[1], params[2]
    dz = z - np.exp(params[3])
    depth = np.maximum(y * np.cos(tilt) - dz * np.sin(tilt), 0.5)
    a, b = x / depth, (-y * np.sin(tilt) - dz * np.cos(tilt)) / depth
    a, b = np.cos(roll) * a + np.sin(roll) * b, -np.sin(roll) * a + np.cos(roll) * b
    return a * f + size[0] / 2, b * f + size[1] / 2


def car_box(params, x, y, heading, size, dims=None):
    """Image box (x1, y1, x2, y2) of a vehicle centred at road position x, y."""
    dims = np.broadcast_to(CAR if dims is None else dims, (len(x), 3))
    c, s = np.cos(heading), np.sin(heading)
    us, vs = [], []
    for along, across, up in SHAPE:
        px = x + along * dims[:, 0] * c - across * dims[:, 1] * s
        py = y + along * dims[:, 0] * s + across * dims[:, 1] * c
        u, v = to_image(params, px, py, up * dims[:, 2], size)
        us.append(u)
        vs.append(v)
    return np.stack([np.min(us, 0), np.min(vs, 0), np.max(us, 0), np.max(vs, 0)], 1)


def place(params, boxes, heading, size, dims=None):
    """Road position whose car sits at each box's bottom centre, and that car's box."""
    u, v = (boxes[:, 0] + boxes[:, 2]) / 2, boxes[:, 3]
    aim_u, aim_v = u.copy(), v - 0.25 * (boxes[:, 3] - boxes[:, 1])
    for _ in range(4):
        x, y = to_ground(params, aim_u, aim_v, size)
        got = car_box(params, x, y, heading, size, dims)
        aim_u = aim_u + np.clip(u - (got[:, 0] + got[:, 2]) / 2, -50, 50)
        aim_v = aim_v + np.clip(v - got[:, 3], -50, 50)
    return x, y, got


# -------------------------------------------------------------------- tracking

def track(det, times):
    """Link boxes between frames. Returns tracks as arrays of (time, x1, y1, x2, y2, score, class)."""
    done, live = [], []
    order = np.argsort(det[:, 0], kind="stable")
    det = det[order]
    starts = np.searchsorted(det[:, 0], np.arange(len(times) + 1))
    for i, t in enumerate(times):
        now = det[starts[i]:starts[i + 1]]
        keep = []
        for tr in live:
            (done if t - tr["rows"][-1][0] > 0.4 else keep).append(tr)
        live = keep
        used = set()
        if live and len(now):
            last = np.array([tr["rows"][-1][1:5] for tr in live])
            shift = np.array([tr["velocity"] * (t - tr["rows"][-1][0]) for tr in live])
            predicted = last + np.tile(shift, 2)
            centre = lambda b: np.stack([(b[:, 0] + b[:, 2]) / 2, (b[:, 1] + b[:, 3]) / 2], 1)
            extent = lambda b: np.stack([b[:, 2] - b[:, 0], b[:, 3] - b[:, 1]], 1)
            scale = extent(last)[:, None]
            cost = np.linalg.norm((centre(predicted)[:, None] - centre(now[:, 1:5])[None]) / scale, axis=2)
            cost += np.abs(np.log(extent(now[:, 1:5])[None] / scale)).sum(2)
            fresh = np.array([len(tr["rows"]) < 3 for tr in live])
            limit = np.where(fresh, 1.3, 0.7)[:, None]
            rows, cols = linear_sum_assignment(np.where(cost < limit, cost, 1e3))
            for r, c in zip(rows, cols):
                if cost[r, c] >= limit[r, 0]:
                    continue
                tr, box = live[r], now[c, 1:5]
                dt = t - tr["rows"][-1][0]
                moved = (centre(box[None]) - centre(last[r:r + 1]))[0] / max(dt, 1e-3)
                blend = 1.0 if len(tr["rows"]) < 2 else 0.4
                tr["velocity"] = blend * moved + (1 - blend) * tr["velocity"]
                tr["rows"].append((t, *now[c, 1:]))
                used.add(c)
        for c in range(len(now)):
            if c not in used and now[c, 5] >= 0.5:
                live.append({"rows": [(t, *now[c, 1:])], "velocity": np.zeros(2)})
    return [np.array(tr["rows"]) for tr in done + live if len(tr["rows"]) >= 6]


def clean(tracks, det, times, size):
    """Drop boxes cut off by the frame edge or another vehicle, and tiny ones. Returns the cars that
    move, and the cars that sit still somewhere a moving car also drove (so not parked)."""
    by_frame = {t: det[det[:, 0] == i, 1:5] for i, t in enumerate(times)}
    out, still = [], []
    for tr in tracks:
        if np.mean(tr[:, 6] == CAR_CLASS) < 0.7:
            continue
        b = tr[:, 1:5]
        w, h = b[:, 2] - b[:, 0], b[:, 3] - b[:, 1]
        ok = (b[:, 0] > 4) & (b[:, 1] > 4) & (b[:, 2] < size[0] - 4) & (b[:, 3] < size[1] - 4)
        ok &= (np.minimum(w, h) >= MIN_BOX * 0.6) & (np.maximum(w, h) >= MIN_BOX) & (tr[:, 5] > 0.5)
        for i in np.flatnonzero(ok):
            others = by_frame[tr[i, 0]]
            overlap = (np.minimum(others[:, 2], b[i, 2]) - np.maximum(others[:, 0], b[i, 0])).clip(0) \
                * (np.minimum(others[:, 3], b[i, 3]) - np.maximum(others[:, 1], b[i, 1])).clip(0)
            ok[i] = np.sum(overlap > 0.05 * w[i] * h[i]) <= 1  # itself
        tr = tr[ok]
        if len(tr) < 6 or tr[-1, 0] - tr[0, 0] < 0.5:
            continue
        travelled = np.hypot(*(tr[-1, [1, 4]] - tr[0, [1, 4]]))
        if travelled > 1.0 * np.median(np.maximum(w, h)):
            out.append(tr)
        elif tr[-1, 0] - tr[0, 0] > 2 and travelled / (tr[-1, 0] - tr[0, 0]) < 0.3 * np.median(np.maximum(w, h)):
            still.append(tr)  # watched for a while and barely moved, not just glimpsed
    if out:
        lanes = np.concatenate(out)
        spots = np.array([np.median(tr[:, 1:5], 0) for tr in still]).reshape(-1, 4)
        x, y = (lanes[:, 1] + lanes[:, 3]) / 2, (lanes[:, 2] + lanes[:, 4]) / 2
        still = [tr for tr, (x1, y1, x2, y2) in zip(still, spots)
                 if np.any((x > x1) & (x < x2) & (y > y1) & (y < y2))]
    return out, still


# ------------------------------------------------------------------- estimation

@dataclass
class Samples:
    """A few moments from every track, with the box a little before and after for heading."""
    box: np.ndarray
    before: np.ndarray
    after: np.ndarray
    owner: np.ndarray
    legs: np.ndarray  # rows of (sample, sample, sample): start, middle and end of a crossing
    time: np.ndarray

    def pick(self, tracks):
        """The same samples with whole tracks repeated or left out."""
        rows = [np.flatnonzero(self.owner == n) for n in tracks]
        first = np.cumsum([0] + [len(r) for r in rows])
        legs = [(a, a + (len(r) - 1) // 2, a + len(r) - 1) for a, r in zip(first, rows)]
        rows = np.concatenate(rows)
        return Samples(self.box[rows], self.before[rows], self.after[rows], self.owner[rows],
                       np.array(legs), self.time[rows])


def sample(tracks, per_track=8):
    box, before, after, owner, legs, time = [], [], [], [], [], []
    for n, tr in enumerate(tracks):
        first = len(box)
        for i in np.unique(np.linspace(0, len(tr) - 1, per_track).astype(int)):
            # Half a second either side, or longer for a slow car, until it has clearly moved.
            moved = np.hypot(*(tr[:, [1, 4]] - tr[i, [1, 4]]).T)
            far = np.flatnonzero(moved > 0.75 * np.max(tr[i, 3:5] - tr[i, 1:3]))
            low = min(np.searchsorted(tr[:, 0], tr[i, 0] - 0.5), max(far[far < i], default=0))
            high = max(np.searchsorted(tr[:, 0], tr[i, 0] + 0.5, "right") - 1,
                       min(far[far > i], default=len(tr) - 1))
            near = np.arange(low, high + 1)
            half = max(1, len(near) // 3)
            box.append(tr[i, 1:5])
            before.append(tr[near[:half], 1:5].mean(0))
            after.append(tr[near[-half:], 1:5].mean(0))
            owner.append(n)
            time.append(tr[i, 0])
        legs.append((first, first + (len(box) - 1 - first) // 2, len(box) - 1))
    return Samples(np.array(box), np.array(before), np.array(after), np.array(owner),
                   np.array(legs), np.array(time))


def heading_of(params, before, after, size):
    ax, ay = to_ground(params, (before[:, 0] + before[:, 2]) / 2, before[:, 3], size)
    bx, by = to_ground(params, (after[:, 0] + after[:, 2]) / 2, after[:, 3], size)
    return np.arctan2(by - ay, bx - ax)


def misfit(params, s, size, dims=None):
    """Log ratio of modelled to seen box width and height for each sample, and of each car's speed
    in the second half of its crossing to the first."""
    x, y, got = place(params, s.box, heading_of(params, s.before, s.after, size), size, dims)
    seen = np.stack([s.box[:, 2] - s.box[:, 0], s.box[:, 3] - s.box[:, 1]], 1)
    model = np.stack([got[:, 2] - got[:, 0], got[:, 3] - got[:, 1]], 1)
    a, b, c = s.legs.T
    first = np.hypot(x[b] - x[a], y[b] - y[a]) / (s.time[b] - s.time[a])
    second = np.hypot(x[c] - x[b], y[c] - y[b]) / (s.time[c] - s.time[b])
    change = np.log(np.maximum(second, 0.1) / np.maximum(first, 0.1))
    return np.log(np.maximum(model, 1e-3) / seen), change


# Zoom 0.75 is a 67 degree wide view, about the widest a traffic camera lens goes.
LOW = np.array([np.log(0.75), 0.02, -0.12, np.log(3.0)])
HIGH = np.array([np.log(8.0), 1.2, 0.12, np.log(80.0)])


def fit_camera(s, size, starts=None, dims=None, steady=STEADY):
    """Best (log zoom, tilt, roll, log height). Zoom is focal length / image width. `steady` weighs
    each car (or all of them) holding its speed."""
    if starts is None:  # try many starting points on some of the cars, then finish on all of them
        few = np.unique(np.linspace(0, len(s.legs) - 1, 40).astype(int))
        some = s.pick(few)
        grid = [(np.log(f), t, 0.0, np.log(12.0)) for f in (0.8, 1.6, 3.5) for t in (0.1, 0.25, 0.5)]
        starts = [fit_camera(some, size, grid, dims, np.broadcast_to(steady, len(s.legs))[few])]

    def cost(p):
        # The roll prior is mild: these cameras are mounted close to level.
        boxes, change = misfit(p, s, size, dims)
        return np.concatenate([boxes.ravel(), steady * change, [p[2] / 0.03 * 0.3]])
    best = None
    for start in starts:
        r = least_squares(cost, np.clip(start, LOW + 1e-6, HIGH - 1e-6), bounds=(LOW, HIGH),
                          loss="soft_l1", f_scale=0.1, x_scale=(0.3, 0.05, 0.02, 0.3), max_nfev=60)
        if best is None or r.cost < best.cost:
            best = r
    return best.x


def track_speeds(params, tracks, size):
    """Per car: speed (m/s), heading (radians, 90 degrees = straight away from the camera), and
    later/earlier speed ratio."""
    speeds, headings, ratios = [], [], []
    for tr in tracks:
        t, b = tr[:, 0], tr[:, 1:5]
        ends = [np.average(b[np.abs(t - x) <= 0.25], axis=0)[None] for x in (t[0], t[-1])]
        heading = heading_of(params, *ends, size)[0]
        x, y, _ = place(params, b, np.full(len(t), heading), size)

        def slope(k):
            return np.hypot(np.polyfit(t[k], x[k], 1)[0], np.polyfit(t[k], y[k], 1)[0])
        speeds.append(slope(slice(None)))
        headings.append(heading)
        half = t < (t[0] + t[-1]) / 2
        enough = min(half.sum(), (~half).sum()) >= 5 and t[-1] - t[0] > 1.5
        # Far half over near half, whichever way the car is driving.
        ratio = slope(~half) / max(slope(half), 1e-3) if enough else np.nan
        ratios.append(ratio if np.sin(heading) > 0 else 1 / max(ratio, 1e-3))
    return np.array(speeds), np.array(headings), np.array(ratios)


def split(headings):
    """Which of the road's two directions each car drives in (0 or 1), and names for them."""
    axis = np.angle(np.mean(np.exp(2j * headings))) / 2
    if abs(np.sin(axis)) > 0.35:
        axis, names = (axis if np.sin(axis) > 0 else axis + np.pi), ("away", "toward")
    else:  # the road crosses the view
        axis, names = (axis if np.cos(axis) > 0 else axis + np.pi), ("right", "left")
    return (np.cos(headings - axis) < 0).astype(int), names


def side_of(still, tracks, way):
    """Direction of each stopped car: the one most cars drive in where it stands."""
    boxes = np.concatenate(tracks)
    which = np.repeat(way, [len(tr) for tr in tracks])
    x, y = (boxes[:, 1] + boxes[:, 3]) / 2, (boxes[:, 2] + boxes[:, 4]) / 2
    sides = []
    for tr in still:
        x1, y1, x2, y2 = np.median(tr[:, 1:5], 0)
        here = which[(x > x1) & (x < x2) & (y > y1) & (y < y2)]
        sides.append(int(np.mean(here) > 0.5) if len(here) else 0)
    return np.array(sides, int)


def level(confidence):
    return "high" if confidence >= HIGH_CONFIDENCE else "low" if confidence < LOW_CONFIDENCE else "medium"


@dataclass
class Direction:
    """Traffic going one way. Speeds in m/s."""
    name: str                       # "toward" or "away" from the camera, or "left" / "right"
    cars: int                       # moving and stopped
    stopped: int
    speed: float = np.nan           # median car
    spread: tuple = (np.nan, np.nan)    # slowest and fastest tenth of cars
    interval: tuple = (np.nan, np.nan)  # where the true median probably is
    confidence: float = 0.0         # 0 to 1; a ranking, not a probability
    doubts: list = field(default_factory=list)  # checks at or past their limit

    @property
    def level(self):
        return level(self.confidence) if np.isfinite(self.speed) else "none"


@dataclass
class Result:
    directions: list = field(default_factory=list)
    problem: str = ""               # why there is no estimate at all
    params: np.ndarray = None
    way: np.ndarray = None          # index into directions, per track
    misfit: float = np.nan


def score(checks):
    """Confidence, and what to say about the checks at or past their limit."""
    return (float(np.prod([1 / (1 + x ** sharp) for x, sharp, _ in checks])),
            [text for x, _, text in checks if x >= 1])


def estimate(tracks, size, still=(), moved=0.0, resamples=12, seed=0):
    """Speed of traffic each way. The camera is fitted once, from the moving tracks in both
    directions; `still` cars only count towards the speed. `moved` is camera shift in pixels."""
    result = Result()
    if len(tracks) < FEWEST:
        result.problem = f"only {len(tracks)} usable cars"
        return result
    s = sample(tracks)
    p = fit_camera(s, size)
    speeds, headings, ratios = track_speeds(p, tracks, size)
    way, names = split(headings)
    parked = side_of(still, tracks, way)

    def typical(speeds, way, d):
        """Median speed in direction d, stopped cars included."""
        both = np.append(speeds[way == d], np.zeros(np.sum(parked == d)))
        return float(np.median(both)) if len(both) else np.nan
    jam = np.array([typical(speeds, way, d) < JAM for d in (0, 1)])
    steady = np.where(jam[way], 0.0, STEADY)
    if np.any(jam[way]):
        p = fit_camera(s, size, steady=steady)
        speeds, _, ratios = track_speeds(p, tracks, size)
    result.params, result.way = p, way
    result.misfit = float(np.median(np.abs(misfit(p, s, size)[0])) * 1.48)

    rng, redo = np.random.default_rng(seed), []
    for _ in range(resamples):
        chosen = rng.integers(0, len(tracks), len(tracks))
        q = fit_camera(s.pick(chosen), size, [p], steady=steady[chosen])
        again = track_speeds(q, tracks, size)[0][chosen]
        redo.append([typical(again, way[chosen], d) for d in (0, 1)])
    redo = np.array(redo)
    # Seen from low down the road, distance along it rests on small differences in box shape.
    other = [track_speeds(fit_camera(s, size, [p], CAR * [1, 1, k], steady), tracks, size)[0]
             for k in (0.95, 1.05)]

    at_limit = np.any(p[[1, 3]] < LOW[[1, 3]] + 0.01) or np.any(p[[0, 1, 3]] > HIGH[[0, 1, 3]] - 0.01)
    # Checks are (how far towards the limit, how sharply it bites there, what to say).
    shared = [
        (MIN_TILT / p[1], 4, "view is too flat to judge distance"),
        (MIN_TRACKS / len(tracks), 4, f"only {len(tracks)} usable cars in all"),
        (result.misfit / MAX_MISFIT, 4, "boxes don't look like cars on a flat road"),
        (moved / MAX_SHIFT, 4, "camera moved"),
        (1.25 if at_limit else 0.0, 4, "camera fit ran to a limit"),
    ]
    trend = ratios[~jam[way]]  # jammed cars really do change speed
    drift = abs(np.log(np.nanmedian(trend))) / np.log(1 + MAX_DRIFT) if np.any(np.isfinite(trend)) else 0.0
    shared.append((drift, 4, "near and far speeds disagree"))

    for d in (0, 1):
        mine, stopped = way == d, int(np.sum(parked == d))
        cars = int(mine.sum()) + stopped
        side = Direction(names[d], cars, stopped)
        result.directions.append(side)
        if cars < FEWEST_ONE_WAY or not mine.any():
            side.doubts.append(f"only {cars} cars this way" if cars else "no cars seen this way")
            continue
        side.speed = typical(speeds, way, d)
        side.spread = tuple(float(v) for v in
                            np.percentile(np.append(speeds[mine], np.zeros(stopped)), [10, 90]))
        again = redo[np.isfinite(redo[:, d]), d]
        wobble = np.std(again) / max(side.speed, 2.0 / MAX_SPREAD)
        risk = max(abs(np.log(np.median(o[mine]) / np.median(speeds[mine]))) for o in other)
        side.confidence, side.doubts = score(shared + [
            (risk / MAX_ANGLE_RISK, 4, "answer hinges on the assumed car height"),
            (wobble / MAX_SPREAD, 4, "answer depends on which cars are used"),
            (MIN_ONE_WAY / cars, 4, f"only {cars} cars this way"),
            (side.speed / MAX_SPEED, 12, "too fast to be real"),
        ])
        # The checks catch errors the resampling can't see, so doubt widens the range too.
        width = 1.64 * np.sqrt(np.var(np.log(np.maximum(again, 0.2))) + risk ** 2
                               + (0.08 + 0.25 * (1 - side.confidence)) ** 2)
        side.interval = (side.speed * np.exp(-width), side.speed * np.exp(width))
    return result


def load(path):
    d = np.load(path)
    size = tuple(int(v) for v in d["size"])
    tracks, still = clean(track(d["det"], d["times"]), d["det"], d["times"], size)
    shift = d["drift"][:, 1:3]
    moved = float(np.percentile(np.hypot(*(shift - np.median(shift, 0)).T), 90))
    return tracks, still, size, moved


def describe(side):
    """One direction in words, in mph."""
    if side.level == "none":
        return f"{side.name:6} no speed: {'; '.join(side.doubts)}"
    low, high = (v * MPH for v in side.interval)
    slow, fast = (v * MPH for v in side.spread)
    return (f"{side.name:6} {side.speed * MPH:3.0f} mph  {side.level:6} {side.confidence * 100:3.0f}  "
            f"range {low:.0f}-{high:.0f}  most cars {slow:.0f}-{fast:.0f}  "
            f"({side.cars} cars, {side.stopped} stopped)  {'; '.join(side.doubts)}")


def report(path):
    tracks, still, size, moved = load(path)
    r = estimate(tracks, size, still, moved)
    lines = [Path(path).stem + (f"  no estimate: {r.problem}" if r.problem else "")]
    return "\n".join(lines + ["  " + describe(side) for side in r.directions])


def main():
    from concurrent.futures import ProcessPoolExecutor
    with ProcessPoolExecutor(8) as pool:
        for line in pool.map(report, sys.argv[1:]):
            print(line, flush=True)


if __name__ == "__main__":
    main()
