"""Draw one frame of a clip with each car's estimated speed.

    python overlay.py CLIP OUT.jpg [SECONDS]     (needs CLIP's .npz beside it)
"""
import sys
from pathlib import Path

import cv2
import numpy as np

import estimate as e
from detect import frames


def main():
    path, out = Path(sys.argv[1]), sys.argv[2]
    at = float(sys.argv[3]) if len(sys.argv) > 3 else 30.0
    tracks, still, size, moved = e.load(path.with_suffix(".npz"))
    r = e.estimate(tracks, size, still, moved)
    if r.params is None:
        sys.exit(r.problem)
    speeds, _, _ = e.track_speeds(r.params, tracks, size)
    t, image = next(((t, im) for t, im in frames(path) if t >= at), (None, None))
    if image is None:
        sys.exit(f"{path.name} ends before {at:g} s; give an earlier time")
    zoom = max(1, round(1280 / size[0]))
    image = cv2.resize(cv2.cvtColor(image, cv2.COLOR_RGB2BGR), None, fx=zoom, fy=zoom)
    for tr, v in zip(tracks, speeds):
        i = int(np.argmin(np.abs(tr[:, 0] - t)))
        if abs(tr[i, 0] - t) > 0.04:
            continue
        x1, y1, x2, y2 = (tr[i, 1:5] * zoom).astype(int)
        cv2.rectangle(image, (x1, y1), (x2, y2), (0, 220, 255), 2)
        for colour, width in (((0, 0, 0), 5), ((255, 255, 255), 2)):
            cv2.putText(image, f"{v * e.MPH:.0f}", (x1, y1 - 6), 0, 0.8, colour, width)
    for row, side in enumerate(reversed(r.directions)):
        text = f"{side.name}: " + (f"{side.speed * e.MPH:.0f} mph, {side.level} confidence"
                                   if side.level != "none" else "no speed")
        for colour, width in (((0, 0, 0), 6), ((255, 255, 255), 2)):
            cv2.putText(image, text, (20, image.shape[0] - 24 - 40 * row), 0, 1.0, colour, width)
    cv2.imwrite(out, image)


if __name__ == "__main__":
    main()
