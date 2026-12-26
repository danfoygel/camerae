"""Check the size-based scale against lane dashes, which the estimator never sees.

    python check_dashes.py CLIP [CLIP ...]              compare with the marks in dashes.json
    python check_dashes.py --draw OUT_DIR CLIP [...]    draw top-down views, to make new marks

Both need the .npz from detect.py beside each clip. California freeway lane dashes repeat every
48 ft (14.63 m). dashes.json holds, per camera, the pixel positions of consecutive dashes on one
lane line, marked by hand. "1.05x" means the estimated distances, and so the speeds, are 5% long.
Marks are only good while the camera points the same way.
"""
import json
import sys
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import cv2
import numpy as np

import estimate as e
from detect import frames

CYCLE = 14.63
STEP = 0.1  # metres per top-down pixel


def background(path, count=60):
    kept = [im for i, (_, im) in enumerate(frames(path)) if i % 15 == 0][:count]
    return np.median(np.stack(kept), 0).astype(np.uint8)


def top_down(image, params, heading, along, across):
    """Rows run along the road, columns across it. Outside the image is black."""
    s, d = np.meshgrid(np.arange(*along, STEP), np.arange(*across, STEP), indexing="ij")
    x, y = s * np.cos(heading) - d * np.sin(heading), s * np.sin(heading) + d * np.cos(heading)
    size = (image.shape[1], image.shape[0])
    u, v = e.to_image(params, x, y, 0.0, size)
    u[y < 3] = -1
    return cv2.remap(image, u.astype(np.float32), v.astype(np.float32), cv2.INTER_LINEAR)


def compare(path):
    tracks, still, size, moved = e.load(path.with_suffix(".npz"))
    marks = json.loads((Path(__file__).parent / "dashes.json").read_text()).get(path.stem)
    r = e.estimate(tracks, size, still, moved)
    if r.params is None or not marks:
        return path.stem, r, None, np.nan
    marks = np.array(marks)
    x, y = e.to_ground(r.params, marks[:, 0], marks[:, 1], size)
    # Which way do the cars nearest the marked lane line drive?
    votes = []
    for u, v in marks:
        near = [np.min(np.hypot((tr[:, 1] + tr[:, 3]) / 2 - u, tr[:, 4] - v)) for tr in tracks]
        votes += list(r.way[np.argsort(near)[:5]])
    return path.stem, r, int(np.mean(votes) > 0.5), float(np.hypot(np.diff(x), np.diff(y)).sum() / ((len(marks) - 1) * CYCLE))


def draw(path, out_dir):
    tracks, _, size, _ = e.load(path.with_suffix(".npz"))
    params = e.fit_camera(e.sample(tracks), size)
    image = background(path)
    lines, starts = [], []
    for tr in tracks:
        x, y = e.to_ground(params, (tr[:, 1] + tr[:, 3]) / 2, tr[:, 4], size)
        lines.append(np.arctan2(y[-1] - y[0], x[-1] - x[0]) * 2)
        starts.append((x, y))
    heading = np.angle(np.mean(np.exp(1j * np.array(lines)))) / 2
    if np.sin(heading) < 0:
        heading += np.pi
    s = np.concatenate([x * np.cos(heading) + y * np.sin(heading) for x, y in starts])
    d = np.concatenate([-x * np.sin(heading) + y * np.cos(heading) for x, y in starts])
    along, across = np.percentile(s, [2, 90]), np.percentile(d, [2, 98]) + [-3, 3]
    along[1] = min(along[1], along[0] + 160)
    flat = top_down(image, params, heading, along, across)
    picture = cv2.cvtColor(flat, cv2.COLOR_RGB2BGR)[::-1].copy()
    for k in np.arange(0, len(flat) * STEP, CYCLE):     # ticks at the true dash spacing
        cv2.line(picture, (0, int(len(flat) - 1 - k / STEP)), (12, int(len(flat) - 1 - k / STEP)), (0, 0, 255), 2)
    cv2.imwrite(str(out_dir / f"{path.stem}-top.png"), picture)
    np.savez(out_dir / f"{path.stem}-top.npz", params=params, heading=heading, along=along,
             across=across, rows=len(flat))


def main():
    args = sys.argv[1:]
    if args[0] == "--draw":
        out_dir = Path(args[1])
        out_dir.mkdir(parents=True, exist_ok=True)
        for name in args[2:]:
            draw(Path(name), out_dir)
        return
    scored = []
    with ProcessPoolExecutor(8) as pool:
        for name, r, marked, ratio in pool.map(compare, map(Path, args)):
            print(name + (f"  no estimate: {r.problem}" if r.problem else ""))
            for d, side in enumerate(r.directions):
                true = ""
                if d == marked and side.level != "none":
                    true = f"[dashes {side.speed / ratio * e.MPH:.0f} mph, distances {ratio:.2f}x]  "
                    scored.append((side.level, abs(ratio - 1),
                                   side.interval[0] <= side.speed / ratio <= side.interval[1]))
                print(f"  {true}{e.describe(side)}", flush=True)
    for level in ("high", "medium", "low"):
        errors = [x for name, x, _ in scored if name == level]
        if errors:
            inside = sum(hit for name, _, hit in scored if name == level)
            print(f"{level}: {len(errors)} marked, median error {np.median(errors):.0%}, "
                  f"worst {max(errors):.0%}, dashes inside range {inside}/{len(errors)}")


if __name__ == "__main__":
    main()
