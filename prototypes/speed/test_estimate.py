"""Synthetic traffic with a known camera and known speeds: does the estimator get them back?"""
import numpy as np
import pytest

import estimate as e

SIZE = (1280, 720)


def sides(result):
    return {side.name: side for side in result.directions}


def check(result, true, within):
    """Every direction with traffic is close to the true speed."""
    print(f"true {true:.1f}", [(d.name, round(d.speed, 1), d.level, d.doubts) for d in result.directions])
    busy = [side for side in result.directions if side.cars]
    assert busy
    for side in busy:
        assert abs(side.speed / true - 1) < within


def traffic(zoom, tilt, height, road_angle, speed, cars=60, noise=0.04, seed=1, size_factor=1.0):
    """Tracks of varied cars driving both ways on a straight road at road_angle (90 = straight ahead)."""
    rng = np.random.default_rng(seed)
    params = np.array([np.log(zoom), np.radians(tilt), 0.0, np.log(height)])
    cx, cy = (float(v[0]) for v in e.to_ground(params, np.array([640.0]), np.array([430.0]), SIZE))
    tracks, true = [], []
    for n in range(cars):
        way = 1 if n % 2 else -1
        heading = np.radians(road_angle) + (0 if way > 0 else np.pi)
        v = speed * rng.normal(1, 0.07)
        dims = e.CAR * size_factor * rng.normal(1, [0.08, 0.05, 0.10])
        side = way * rng.uniform(3, 14)
        t = np.arange(-6, 6, 1 / 15)
        x = cx + v * t * np.cos(heading) + side * np.sin(np.radians(road_angle))
        y = cy + v * t * np.sin(heading) - side * np.cos(np.radians(road_angle))
        ahead = y > 5
        b = e.car_box(params, x, y, np.full(len(t), heading), SIZE, dims)
        w, h = b[:, 2] - b[:, 0], b[:, 3] - b[:, 1]
        b += rng.normal(0, noise, b.shape) * np.stack([w, h, w, h], 1)
        ok = ahead & (b[:, 0] > 4) & (b[:, 1] > 4) & (b[:, 2] < 1276) & (b[:, 3] < 716) & (w > 18) & (h > 11)
        if ok.sum() >= 15:
            rows = np.column_stack([t, b, np.ones(len(t)), np.full(len(t), 3)])[ok]
            tracks.append(rows)
            true.append(v)
    return tracks, float(np.median(true))


@pytest.mark.parametrize("zoom,tilt,height,angle", [
    (1.0, 18, 12, 70),
    (1.0, 14, 10, 40),
    (1.8, 12, 15, 75),
    (0.8, 25, 9, 20),
])
def test_recovers_speed(zoom, tilt, height, angle):
    tracks, true = traffic(zoom, tilt, height, angle, speed=29, cars=150)
    r = e.estimate(tracks, SIZE, resamples=4)
    check(r, true, 0.12)


def test_slow_traffic_reads_slow():
    tracks, true = traffic(1.0, 18, 12, 70, speed=9)
    r = e.estimate(tracks, SIZE, resamples=2)
    check(r, true, 0.12)


def test_wrong_size_assumption_carries_straight_through():
    tracks, true = traffic(1.0, 18, 12, 70, speed=29, size_factor=1.1)
    r = e.estimate(tracks, SIZE, resamples=2)
    for side in r.directions:
        assert side.speed / true == pytest.approx(1 / 1.1, abs=0.08)


def test_too_few_cars_lowers_confidence():
    tracks, _ = traffic(1.0, 18, 12, 70, speed=29, cars=12)
    few = e.estimate(tracks, SIZE, resamples=4)
    assert all(side.level == "low" and np.isfinite(side.speed) for side in few.directions)
    assert e.estimate(tracks[:4], SIZE).problem


def test_doubts_impossible_speed():
    tracks, _ = traffic(1.0, 18, 12, 70, speed=50)
    for side in e.estimate(tracks, SIZE, resamples=2).directions:
        assert "too fast to be real" in side.doubts and side.level == "low"


def queue(away, toward, seconds=40, seed=3):
    """Two lanes each way, each side given as (rolling speed, share of time stopped). Returns
    detections, times and the true mean speeds away and toward."""
    rng, times = np.random.default_rng(seed), np.arange(0, seconds, 1 / 15)
    params = np.array([0.0, np.radians(18), 0.0, np.log(12.0)])
    cx, cy = (float(v[0]) for v in e.to_ground(params, np.array([640.0]), np.array([430.0]), SIZE))
    c, s, det, speeds = np.cos(np.radians(70)), np.sin(np.radians(70)), [], ([], [])
    for lane in range(4):
        way, side = (1 if lane % 2 else -1), 3 + 3.7 * (lane // 2)
        rolling, stopped = away if way > 0 else toward
        gap = 9 + rolling
        going = (times + rng.uniform(0, 15)) % 15 > 15 * stopped
        v = rolling * np.convolve(going, np.ones(30) / 30, "same")
        along = np.cumsum(v) / 15
        for k in range(-int(140 / gap), int((along[-1] + 140) / gap)):
            pos = way * (along - gap * k)
            x, y = cx + pos * c + way * side * s, cy + pos * s - way * side * c
            heading = np.full(len(times), np.radians(70) + (0 if way > 0 else np.pi))
            b = e.car_box(params, x, y, heading, SIZE, e.CAR * rng.normal(1, [0.08, 0.05, 0.10]))
            wh = np.stack([b[:, 2] - b[:, 0], b[:, 3] - b[:, 1]] * 2, 1)
            b = b + rng.normal(0, 0.02, b.shape) * wh
            for i in np.flatnonzero((y > 5) & (b[:, 0] > 0) & (b[:, 1] > 0) & (b[:, 2] < 1280)
                                    & (b[:, 3] < 720) & (wh[:, 0] > 14)):
                det.append((i, *b[i], 0.9, 3))
                speeds[way < 0].append(v[i])
    return np.array(det), times, float(np.mean(speeds[0])), float(np.mean(speeds[1]))


@pytest.mark.parametrize("away,toward", [
    ((6, 0.0), (6, 0.0)),      # slow both ways
    ((6, 0.5), (6, 0.5)),      # stop and go both ways
    ((6, 0.5), (29, 0.0)),     # jammed one way, clear the other
    ((29, 0.0), (6, 0.5)),
])
def test_each_direction_gets_its_own_speed(away, toward):
    det, times, true_away, true_toward = queue(away, toward)
    moving, still = e.clean(e.track(det, times), det, times, SIZE)
    r = sides(e.estimate(moving, SIZE, still, resamples=2))
    for name, true in (("away", true_away), ("toward", true_toward)):
        print(f"{name} true {true:.1f} got {r[name].speed:.1f} stopped {r[name].stopped} {r[name].level}")
        assert abs(r[name].speed - true) < max(2.0, 0.12 * true)  # m/s


def test_road_across_the_view_is_left_and_right():
    tracks, true = traffic(1.0, 18, 12, 5, speed=13, cars=150)
    r = e.estimate(tracks, SIZE, resamples=2)
    assert all(sides(r)[name].cars > 20 for name in ("left", "right"))
    check(r, true, 0.12)


def test_tracker_keeps_cars_apart():
    times = np.arange(0, 3, 1 / 15)
    det = []
    for i, t in enumerate(times):
        for lane in range(3):
            x = 100 + 200 * t + 30 * lane
            y = 200 + 60 * lane
            det.append((i, x, y, x + 60, y + 40, 0.9, 3))
    tracks = e.track(np.array(det), times)
    assert len(tracks) == 3 and all(len(t) == len(times) for t in tracks)
