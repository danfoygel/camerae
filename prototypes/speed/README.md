# Traffic speed from vehicle size

A prototype that estimates traffic speed from a highway camera with no per-camera calibration.
Vehicles are the ruler: it looks for the camera position that makes typical-size cars match the
boxes a detector finds all over the image, then uses that to turn pixels into metres. Not part of
the app.

## Run it

Needs `ffmpeg` and `uv`. The detector (RF-DETR Medium, about 390 MB) downloads on first use.

```
uv venv --python 3.12 .venv && uv pip install --python .venv/bin/python -r requirements.txt
.venv/bin/python record.py clips 90 ca-d12-206 ca-d11-88     # camera ids from catalog/cameras.json
.venv/bin/python detect.py clips/*.mkv                       # slow part, roughly a minute per clip
.venv/bin/python estimate.py clips/*.npz
.venv/bin/python overlay.py clips/ca-d12-206.mkv out.jpg     # one frame with speeds drawn on
.venv/bin/python -m pytest -q
```

## How it works

1. `detect.py` finds vehicles. Each frame keeps the video's own timestamp.
2. `estimate.py` links boxes into tracks and drops ones that are cut off, overlapped or tiny.
3. It fits zoom, tilt, roll and height so that a 4.8 x 1.88 x 1.70 m car shape, pointing the way it
   drives, projects to the boxes seen. Cars are also expected to hold their speed as they cross,
   except when traffic is under 35 mph.
4. Speed is distance over time along each track. Each direction gets its own median car, counting
   cars that sit still in a traffic lane, plus the slowest and fastest tenth of cars. The camera is
   fitted once from both directions; only the "under 35 mph" rule is applied to each separately.
5. With at least 8 usable cars in all and 5 in a direction, that direction gets a speed, a
   confidence score and a list of doubts: too few cars, the camera moved, boxes don't fit, near and
   far speeds disagree, the answer hinges on car height or on which cars passed, the view is under 4
   degrees down, the fit ran to a limit, or the median is over 90 mph. Each halves the score at its
   limit.

## Confidence

Each marked lane line is checked against the direction it belongs to.

| Level | Score | Directions with dashes | Median error | Worst |
|---|---|---|---|---|
| high | 50-100 | 10 | 6% | 18% |
| medium | 20-49 | 5 | 4% | 5% |
| low | 0-19 | 7 | 26% | 60% |

The useful line is between low and the rest; high and medium did equally well here. The score ranks
estimates and is not a probability. Its cut-offs were set on these same clips, so check it on new
ones. The bracketed range widens as confidence falls; it held the dash speed on 21 of 22 clips.

Low confidence matters most for slow readings: flat views often read 25-45% low, which looks like a
slowdown that isn't there. Don't take a low-confidence speed as a sign of a jam.

## Results

35 clips from Caltrans cameras, recorded on one clear Saturday morning (26 Dec 2026), 15 of them
picked for looking busy. Of 70 directions, 30 scored high or medium, 37 low and 3 had no cars.

22 clips have lane dashes to check against. Dashes repeat every 48 ft on California freeways and the
estimator never uses them. `check_dashes.py` repeats the check; the marks in `dashes.json` were placed
by hand and only hold while the camera points the same way.

| Camera | Direction | Estimate, mph | From dashes | Error | Confidence |
|---|---|---|---|---|---|
| ca-d3-44 | away | 62 | 59 | +6% | high (87) |
| ca-d11-43 | away | 66 | 70 | -6% | high (82) |
| ca-d12-206 | away | 69 | 74 | -6% | high (81) |
| ca-d11-80 | away | 60 | 73 | -18% | high (78) |
| ca-d3-259 | away | 73 | 71 | +3% | high (77) |
| ca-d3-53 | away | 65 | 67 | -4% | high (66) |
| ca-d12-441 | toward | 67 | 73 | -8% | high (65) |
| ca-d7-268 | away | 75 | 66 | +13% | high (64) |
| ca-d11-72 | toward | 64 | 66 | -4% | high (61) |
| ca-d8-256 | away | 85 | 73 | +16% | high (54) |
| ca-d7-97 | toward | 69 | 65 | +5% | medium (46) |
| ca-d12-169 | toward | 72 | 71 | +1% | medium (45) |
| ca-d10-109 | toward | 63 | 65 | -4% | medium (32) |
| ca-d11-88 | away | 73 | 72 | +2% | medium (27) |
| ca-d6-64 | away | 60 | 62 | -4% | medium (25) |
| ca-d10-99 | toward | 92 | 71 | +30% | low (14) |
| ca-d12-3 | toward | 43 | 58 | -25% | low (14) |
| ca-d7-318 | toward | 65 | 61 | +7% | low (8) |
| ca-d8-165 | away | 37 | 67 | -45% | low (8) |
| ca-d12-82 | away | 52 | 71 | -26% | low (4) |
| ca-d4-69 | away | 51 | 68 | -25% | low (2) |
| ca-d3-344 | toward | 114 | 71 | +60% | low (0) |

These clips were also used to build it: the car height of 1.70 m was picked on nine of them, and the
90 mph and 4 degree limits were added after ca-d3-344 and ca-d12-82 went wrong. Of ten cameras first
tried with everything frozen, seven were accepted and could be checked: six were within 18%, and
ca-d3-344 was 54% off.

No real jam has been checked. In the simulated traffic in `test_estimate.py`, slow, stop-and-go and
one-side-jammed scenes read within 2 mph.

## Known limits

- Speeds follow the assumed car size. 5% taller cars move the answer 2-20% depending on the view,
  and flat views straight down the road are worst. A local mix heavy in pickups will skew it.
- An error like ca-d3-344's that lands on a believable speed would not be caught.
- Directions are named as the camera sees them (toward/away, or left/right), not northbound or
  southbound. Lanes are not separated: a slow lane beside a fast one only shows as a wide spread.
- Many views are poor: 6 of the first 20 clips and 14 of the 15 busy ones score low.
- Not tested: night, rain, real jams, sensors. PeMS detector speeds need a login.
- Medians of many cars only. Single-car speeds are not reliable.
