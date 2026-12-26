"""Record short clips from catalog cameras, several at a time.

    python record.py OUT_DIR SECONDS CAMERA_ID [CAMERA_ID ...]

Streams are copied, not re-encoded, so the video keeps its own timestamps.
"""
import json
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

CATALOG = Path(__file__).resolve().parents[2] / "catalog/cameras.json"


def record(camera, out_dir, seconds):
    path = out_dir / f"{camera['id']}.mkv"
    cmd = ["ffmpeg", "-v", "error", "-y", "-i", camera["hlsURL"], "-t", str(seconds),
           "-map", "0:v:0", "-c", "copy", str(path)]
    start = time.time()
    try:
        # A live playlist starts a few segments back, so this is generous.
        subprocess.run(cmd, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                       timeout=seconds + 45)
    except subprocess.TimeoutExpired:
        pass
    size = path.stat().st_size if path.exists() else 0
    return f"{camera['id']}: {size / 1e6:.1f} MB in {time.time() - start:.0f} s  {camera['name']}"


def main():
    out_dir, seconds, ids = Path(sys.argv[1]), float(sys.argv[2]), sys.argv[3:]
    out_dir.mkdir(parents=True, exist_ok=True)
    cameras = {c["id"]: c for c in json.loads(CATALOG.read_text())["cameras"]}
    with ThreadPoolExecutor(10) as pool:
        for line in pool.map(lambda i: record(cameras[i], out_dir, seconds), ids):
            print(line, flush=True)


if __name__ == "__main__":
    main()
