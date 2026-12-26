"""Find vehicles in recorded clips and save their boxes, one .npz per clip.

    python detect.py CLIP [CLIP ...]

Each output holds, in square-pixel coordinates:
    det    rows of (frame index, x1, y1, x2, y2, score, class)   class 3=car 6=bus 8=truck
    times  each analysed frame's own video timestamp, in seconds
    size   (width, height)
    drift  rows of (time, dx, dy, response): image shift against the first frame
"""
import json
import subprocess
import sys
from pathlib import Path

import cv2
import numpy as np

MIN_INTERVAL = 0.06  # seconds between analysed frames, so 15 fps streams use every frame
VEHICLES = (3, 6, 8)
BATCH = 8


def pixel_aspect(path):
    """How much wider than tall a stored pixel is (1 when the stream doesn't say)."""
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                          "stream=sample_aspect_ratio", "-of", "json", str(path)],
                         capture_output=True, text=True, check=True).stdout
    num, _, den = json.loads(out)["streams"][0].get("sample_aspect_ratio", "1:1").partition(":")
    return float(num) / float(den) if float(num or 0) and float(den or 0) else 1.0


def frames(path):
    """(timestamp, RGB image) at least MIN_INTERVAL apart, resized to square pixels."""
    video, aspect, last = cv2.VideoCapture(str(path)), pixel_aspect(path), -1e9
    while video.grab():
        t = video.get(cv2.CAP_PROP_POS_MSEC) / 1000
        if t - last < MIN_INTERVAL - 0.002:
            continue
        ok, image = video.retrieve()
        if not ok:
            continue
        last = t
        if abs(aspect - 1) > 0.01:
            image = cv2.resize(image, (round(image.shape[1] * aspect), image.shape[0]))
        yield t, cv2.cvtColor(image, cv2.COLOR_BGR2RGB)


def gradient(image):
    gray = cv2.GaussianBlur(cv2.cvtColor(image, cv2.COLOR_RGB2GRAY), (5, 5), 0).astype(np.float32)
    return cv2.magnitude(cv2.Sobel(gray, cv2.CV_32F, 1, 0), cv2.Sobel(gray, cv2.CV_32F, 0, 1))


def detect(model, path):
    det, times, drift, batch, reference = [], [], [], [], None

    def flush():
        if not batch:
            return
        results = model.predict([im for _, im in batch], threshold=0.35)
        for (index, _), r in zip(batch, results if isinstance(results, list) else [results]):
            for box, score, cls in zip(r.xyxy, r.confidence, r.class_id):
                if cls in VEHICLES:
                    det.append((index, *box, score, cls))
        batch.clear()

    size = None
    for t, image in frames(path):
        if reference is None:
            reference, size = gradient(image), (image.shape[1], image.shape[0])
            window = cv2.createHanningWindow(size, cv2.CV_32F)
        if not drift or t - drift[-1][0] > 2:
            (dx, dy), response = cv2.phaseCorrelate(reference, gradient(image), window)
            drift.append((t, dx, dy, response))
        batch.append((len(times), image))
        times.append(t)
        if len(batch) == BATCH:
            flush()
    flush()
    if not times:
        print(f"{path.stem}: no readable frames, skipped", flush=True)
        return
    np.savez_compressed(path.with_suffix(".npz"), det=np.array(det, float).reshape(-1, 7),
                        times=np.array(times), size=np.array(size), drift=np.array(drift))
    print(f"{path.stem}: {len(times)} frames, {len(det)} vehicle boxes", flush=True)


def main():
    from rfdetr import RFDETRMedium  # slow import
    model = RFDETRMedium()
    for name in sys.argv[1:]:
        detect(model, Path(name))


if __name__ == "__main__":
    main()
