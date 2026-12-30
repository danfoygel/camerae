# Camerae

An iPhone app: it opens on a map of the highway cameras around you (tap one for live video).
Enter a start and a destination to get a driving route and see every camera along it in the
order you'll pass them, with live video playing inline.

Coverage today: **California (Caltrans)**, **Nevada (NDOT / nvroads.com)** and **Illinois
(IDOT, the Tollway and three counties, via Travel Midwest)**: about 7,900 cameras, of which
about 2,800 have live HLS video. Illinois is snapshots only.

## How it fits together

```
.github/workflows/catalog.yml (daily)
  tools/build_catalog.py ──► tools/check_catalog.py ──► danfoygel/camerae-catalog (public)
                               (refuses big drops)          v1/cameras.json
                                                                 │
App: newest of bundled catalog/cameras.json and cached download ◄┘ fetched on launch and
                                                                   foreground (6 h minimum)

App (SwiftUI, iOS 18+)
  NearbyMapView home screen: cameras around the current location, thinned to one pin per grid
                cell when zoomed out; tap for a camera card; "Where to?" opens SearchView
  SearchView    from/to with MKLocalSearchCompleter autocomplete, "Current Location", saved Home
  RoutePlanner  MKDirections (with alternates) → RouteGeometry → RouteMatcher (CamCore), per route
  RouteView     route picker, Map with routes + camera dots, ordered camera list
  FullScreenCamera  the open camera in landscape; the only time the app leaves portrait
                (LandscapeAllowed), swipes step through the route or the site's views
  CameraRow     snapshot that refreshes only while on screen; tap to expand; OFFLINE badge
  RouteTraffic  estimated traffic speed at each camera on screen, from MapKit drive times
  FeedHealth    cameras whose latest snapshot was a DOT "unavailable" image
  LivePlayback  one shared AVPlayer that moves to the selected camera, and reloads its stream when
                the app returns from the background
  VideoAccess   Camerae Live subscription (StoreKit 2) and the 72-hour free trial; gates video
  PaywallView   SubscriptionStoreView, shown when play is pressed after the trial

CamCore (Swift package, no UIKit/MapKit)
  RouteMatcher  grid-indexed corridor search → projection for distance along the route →
                road-name filters → ordered list with distance and ETA
  RoadRef       parses "I-80", "I80", "US50", "CA-99 N", "IL 53", "Hwy 50", "215 WB …"
  TrafficReading  the stretch of route around a camera, its speed and congestion level
  TrafficSpeed  (its own module) speeds of the vehicles in the video; Debug builds only
  VideoTrial    the trial's phases: not started, running until start + 72 h, ended
  PlaceholderDetector  16×12 thumbnail compared against the stock error images in
                Resources/Placeholders (the DOTs and counties send these as normal 200 OK images)
```

No server is needed. MapKit does geocoding and routing on the device, matching runs on the
device (about 1 ms for a 350 km route against the full catalog), and AVPlayer plays the DOT
streams directly. Native apps aren't subject to browser CORS rules.

### Matching rules

- A camera must be within 150 m of the route, and is placed in order by its projected
  distance along the route.
- MapKit step instructions describe the maneuver at the **end** of a step's polyline, so the
  road driven along step *i* is the one named in step *i − 1*.
- If both the camera and the route step name a highway, the numbers must match. This drops
  overpasses and crossing freeways.
- A highway camera beside a plain street step ("Turn left onto De Anza Blvd") is rejected as
  an overpass or ramp view.
- Freeway names inherit numbers seen elsewhere on the route ("San Bernardino Fwy, I-10 East").
- Cameras with no road information are kept only within 50 m. When the source gives a camera
  direction (Caltrans N/S/E/W), it must line up with the direction of travel. That field is
  shared by every view on a pole, so it gives the road's axis, not which way a camera looks.
- Matched cameras within 70 m of a site's first camera become one site with several views
  (Caltrans often has a view each way from one pole or intersection). The view direction comes
  from the name ("Looking North", "East View", `T256E --`, "- North", "(N)"). The view looking
  the way the route travels is shown first; unlabeled views rank above ones known to look back.
  When the name doesn't say, the catalog's `facing` is used, if it has one (see "Camera facings").
  The other views are a tap away in the expanded row.

### Traffic speeds

MapKit draws traffic but has no API for reading it. `RouteTraffic` instead asks for the drive
time over the 2 km of route around each camera (`MKDirections.calculateETA`) and shows it as a
speed on the camera's row, with a colored ring on its pin.

- **Clear, Slow or Heavy** compares the speed with the same drive at 3 a.m.: at least 75% of it is
  clear, at least 45% slow, less is heavy. A street that's always slow isn't flagged.
- **It's an average**, so a short jam is diluted.
- A drive whose distance is more than 5% off the stretch was a detour (an endpoint landed on
  another road). It's retried over 3 km, then left without a speed.
- MapKit starts refusing requests at about 50 a minute, so only rows on screen load, at most 30
  requests a minute, and refresh every 5 minutes. Off screen they aren't refreshed, and any speed
  disappears once it's 10 minutes old. Apple's terms don't allow storing map data or
  fetching it in bulk: speeds stay in memory and appear only beside the route's map.

### The catalog

The Catalog workflow rebuilds the catalog daily (and on a push to main that touches the
builder), then publishes it to the public `danfoygel/camerae-catalog` repo. The catalog has
its own repo so each publish can be a single force-pushed commit with stable `v<N>/` paths,
kept apart from the code history. The app downloads
`raw.githubusercontent.com/danfoygel/camerae-catalog/main/v1/cameras.json` (about 185 KB
gzipped) with an ETag, caches it, and switches to it when it's newer than what it has.

- **Schema versions.** `version` in the JSON is the schema. Each version is published at its
  own `v<N>/` path, and the app reads only `CameraCatalog.schemaVersion`, so a breaking change
  goes in as a new version and older builds keep their old feed (it stops updating).
- **Guard.** A source that fails at build time keeps its published cameras, and so does a
  single Caltrans district, so a feed that's down doesn't remove coverage from every phone.
  `tools/check_catalog.py` also stops the publish if any source, Caltrans as a whole included,
  lost more than 20% of its cameras. A single Caltrans district that lost more than 20% is only
  a warning on the run. It counts each source's cameras with live video too, so a bad stream
  check doesn't remove that either. A stopped run saves no stream results, so the next one
  checks the same streams again. Tests: `python3 tools/test_catalog.py`.
- **Stream check.** A full check of every HLS playlist takes over an hour from GitHub's
  runners, so each run probes for 15 minutes, and `stream-health.json` in the catalog repo
  carries every stream's last result forward. A stream loses its video only once two runs have
  found it dead (404 or 410), since a host in maintenance can answer 404 for streams that are
  fine. After the first dead result it goes to the front of the next run; a 200 clears it, and a
  timeout or other error changes nothing. Next come never-checked streams, then the ones checked
  longest ago. Each stream is rechecked about once a week, so a newly dead stream can take that
  long, and one more run, to drop. Tests: `python3 tools/test_stream_check.py`.
- **Camera facings.** A second workflow, Facings, runs several times a day and works out
  which way unlabeled cameras look. `tools/camera_side.py` finds which side of the road the pole
  is on from OpenStreetMap, and `tools/camera_facing.py` asks Claude whether the nearest lanes are
  left or right of the center line; traffic keeps right, so together they give the facing.
  `tools/update_facings.py` looks at 150 cameras a day, only where the sun is up, and keeps the
  answers in `facings.json` in the catalog repo. A facing reaches the catalog (`facing`, degrees from north) once answers from
  three days agree, and is withdrawn if a later one disagrees, since operators turn some cameras.
  Intersections, medians and overpasses are skipped. It spends the `CLAUDE_CODE_OAUTH_TOKEN`
  login's usage, about $1 a day at API prices; `--cameras` in the workflow sets the pace. Nevada
  gets none while nvroads.com refuses GitHub's runners. Tests: `python3 tools/test_facings.py`.
- **Unchanged builds** (only `generatedAt` differs) leave the catalog file alone, so phones'
  ETags stay valid. Each publish is a single force-pushed commit, so the public repo never
  grows.
- **Bundled copy.** `catalog/cameras.json` still ships in the app as the offline first-launch
  fallback. Refresh it before a release with the curl command below.
- **Setup.** The workflow needs a deploy key with write access on `camerae-catalog`, with its
  private half stored here as the `CATALOG_DEPLOY_KEY` secret. `NV511_API_KEY` is an optional
  secret.

### Camerae Live (subscription)

Live video is a subscription; snapshots stay free. Without it, a live camera shows its snapshot
and a play button. The first press starts a 72-hour free trial (no sign-up, no payment), during
which video autoplays as before and a "Free trial · N h left" badge sits on the video (tap it to
subscribe early). After the trial, the play button opens the paywall.

- **Products**: `com.danfoygel.camerae.live.yearly` and `com.danfoygel.camerae.live.monthly`, in one
  subscription group ("Camerae Live"). Prices are $9.99/yr and $0.99/mo; keep
  `Camerae.storekit` in step with App Store Connect so local testing shows the real prices.
- **Trial start** is stored in the keychain, which outlives deleting and reinstalling the app, so
  a reinstall doesn't restart the trial. It's per device (not synced through iCloud).
- **Extending the trial**: "free trial" in the paywall's headline is a link styled as plain text.
  Each tap adds 72 hours (from the current end, or from now once the trial is over) and closes
  the paywall. The added time is kept in the keychain beside the start.
- **Local testing**: the scheme runs with `Camerae.storekit`, so purchases, renewals and
  refunds work in the simulator from Xcode (Debug → StoreKit → Manage Transactions).
- **Debug builds** play every video, with no trial, paywall or upgrade button. To test those, launch
  with `-showPaywall YES`, `-resetVideoTrial YES` (clears the trial) or `-videoTrialSeconds 60`
  (shortens it); any of the three brings them back for that launch.
  Launching with `simctl` skips the StoreKit file, so the paywall there can't load products.

## Running

```bash
# Refresh the bundled fallback from the published catalog
curl -fsSL -o catalog/cameras.json https://raw.githubusercontent.com/danfoygel/camerae-catalog/main/v1/cameras.json

# Run the catalog workflow now instead of waiting for the schedule
gh workflow run catalog.yml

# Build the catalog locally (about 1 min to fetch; the stream health check adds more)
python3 tools/build_catalog.py
python3 tools/build_catalog.py --skip-stream-check   # faster, keeps dead streams

# Core logic tests
cd CamCore && swift test

# Re-render the app icon after editing design/AppIcon.svg (needs Chrome and Pillow)
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --hide-scrollbars \
  --window-size=1024,1024 --screenshot=/tmp/icon.png "file://$PWD/design/AppIcon.svg"
python3 -c "from PIL import Image; Image.open('/tmp/icon.png').convert('RGB').save('App/Assets.xcassets/AppIcon.appiconset/AppIcon.png')"

# Generate the Xcode project and build
xcodegen generate
open Camerae.xcodeproj
```

Development shortcut: launch with `-from "San Francisco, CA" -to "Reno, NV"` to plan a trip at
startup (Xcode scheme → Arguments, or `xcrun simctl launch <device> com.danfoygel.camerae -from … -to …`).
In Debug builds, `-openCamera ca-d3-83` opens that camera's card on the map at startup. With `-from`/`-to` it expands
the camera's row on the route instead, and also takes the site's number there (`-openCamera 5`). The ids are in
`catalog/cameras.json`; one that isn't there logs a line and opens nothing.

## Bug reports

Debug builds have a bug button (a ladybug) on every screen. It opens a form with a picture of the screen, and files what's
sent as an issue in the private `danfoygel/camerae-bugs`, using [BugFiler](https://github.com/danfoygel/bugfiler).
Release builds, so the App Store and TestFlight, have no button, token or BugFiler code.

- **In the code**: `App/BugReports.swift`. A new screen gets `.reportsBugs()` next to its `navigationTitle`, or a
  `BugReportButton` if it has no navigation bar. Reports include the catalog's date, the trial or subscription, and
  whether location is allowed, but never a place, apart from what the picture shows.
- **The token**: a fine-grained GitHub token for `danfoygel/camerae-bugs` only, with Issues: Read and write. Store it
  once in the Mac's keychain with the command below, and `tools/bug-reports-build.sh` puts it in Debug builds. Without
  it, the app still builds and reports wait on the device.

  ```bash
  security add-generic-password -U -a "$USER" -s camerae-bug-reports -w
  ```
- **Building**: BugFiler is a private package, so resolving packages needs a GitHub login that can read it, for Release
  builds too.
- **Keeping it out of Release**: `EXCLUDED_SOURCE_FILE_NAMES` in `project.yml`. `tools/check_release_build.sh` checks a
  built app.
- **Screenshots**: launch with `-hideBugButton YES` to hide the button.

## Vehicle boxes

Debug builds can draw boxes around the cars, buses and trucks in live video: tap the car button on a playing video.
Cars are boxed in yellow, buses and trucks in cyan. Each frame makes its own call, on purpose, so a vehicle that's
near the line, like a pickup, can change color as it goes.
It's off until then, remembers your choice, and `-vehicleBoxes YES` turns it on at launch. Release builds have no
button, model or speed estimator, which `tools/check_release_build.sh` checks.

- **On the device**: `App/VehicleBoxes` reads up to 15 frames a second from the player and runs them through RF-DETR
  Nano on the Neural Engine. No picture leaves the phone. The simulator uses the Mac's processor, about 0.1 s a frame.
- **Following**: `VehicleBoxes` in CamCore works out how each box moves and draws it where the vehicle should be in the
  frame on screen, since finding vehicles takes longer than a frame. A vehicle gets its box the second time it's seen.
- **What it misses**: many distant cars and those packed together in heavy traffic. Tested only on daytime video.
- **Speeds**: each box shows its vehicle's speed, and a badge shows the middle speed each way (up is away from the
  camera), its likely range, how many cars it's from and about how many vehicles go by a minute. The dot is the
  confidence in the speed: green high, yellow medium, gray low. See "Vehicle speeds" and "Vehicles a minute" below.
- **The model**: `VehicleDetector.mlpackage` (27 MB, Apache 2.0) comes from `App/VehicleBoxes/convert_model.py`.

### Vehicle speeds

`TrafficSpeed` (in the CamCore package, Debug builds only) needs no calibration. It assumes the cars are of typical size
on a flat road, and searches for the camera zoom, tilt and height that make them match their boxes. That turns pixels
into meters. It started as a port of `prototypes/speed`, whose README explains the method, and adds:

- **Improves while you watch**: it solves again as more cars pass, up to the last 250, and starts over when the camera
  turns (`ViewWatch`).
- **Distant cars count for less**: their boxes are a few pixels, and roads curve and climb far away.
- **A one-way limit**: a camera that would make traffic average over 80 mph is unlikely. Nothing pulls slow readings up.
- **Trimmed boxes**: the app's detector draws distant cars slightly too big, so `Detection` corrects them.

Checked against lane dashes, a known 48 ft apart, with the app's own detector (December 2026, daytime). "First" are the
22 clips it was tuned on; "new" are 15 of those cameras recorded again later, with nothing changed for them:

| | First: typical error | New: typical error |
|---|---|---|
| After 10 s | 8% | 5% |
| After 20 s | 7% | 4% |
| At the end (60-90 s) | 5% | 4% |
| High confidence, worst | 14% (15 cameras) | 12% (13 cameras) |
| True speed inside the range | 95% | 100% |

- **Flat, zoomed-in views** often read 25-50% low, which looks like a slowdown. They nearly always get a gray dot.
- **Not tested**: real traffic jams, night and rain.

### Vehicles a minute

Each way's count is of the cars, trucks and buses that came into view over the last 5 minutes, or since watching started
(shown after 10 seconds). Those in view at the start don't count, nor does time when no frames came in.

It's rough, so it's shown as "~59/min". The detector misses vehicles, and one that's hidden for a moment counts twice.
On three 44-second clips of rainy or dark freeways (December 2026), the side driving away came out 8-12% above a count
by eye, but one side facing the camera, lost in headlight glare, at under half. Daytime video hasn't been checked.

## Data sources and caveats

- **Caltrans CWWP2** (`cwwp2.dot.ca.gov/data/d{N}/cctv/cctvStatusD{NN}.json`): keyless, with
  HLS streams on `wzmedia.dot.ca.gov`. Caltrans's Conditions of Use treat the content as
  generally public, but confirm before shipping. Some cameras marked "in service" serve a
  "Temporarily Unavailable" image or a dead stream, so the builder probes every playlist and
  drops dead ones.
- **Nevada (nvroads.com)**: the official API needs a free developer key
  (`NV511_API_KEY=… python3 tools/build_catalog.py`). That code path follows the published
  docs but hasn't been run against a real key yet. Without a key, the builder falls back to the
  public list endpoint behind nvroads.com/list/cameras. That endpoint is undocumented, so it's
  for development only; get the key and permission before shipping.
- **Illinois** (IDOT's "Illinois Gateway Traffic Cameras" ArcGIS layer, `TrafficCamerasTM_Public`):
  keyless, CC BY-SA 2.0, about 3,800 views from IDOT, the Tollway, and Lake, DuPage and Kane
  counties; most of the Chicago area's are county intersection cameras. Snapshots only, from
  `cctv.travelmidwest.com` and `lakecountypassage.com`, typically 5 to 15 minutes old. The
  layer has no road field: the builder takes the road from the snapshot's file name and the
  location text, and spells Illinois routes `SR-` because 1.0's road parser doesn't read `IL-`
  (1.1 does). DuPage and Lake County serve a "Snapshots Unavailable" image for dead cameras;
  1.1 recognizes it, while 1.0 shows it as is. Travel Midwest also has live video for some
  cameras, but only through its site's undocumented API, so the builder doesn't use it.
- Attribution for each source is shown at the bottom of every route.

## App Store

- `appstore/listing.md`: name, description, keywords, privacy answers and review notes to paste
  into App Store Connect.
- `appstore/screenshots/`: screenshots (6.9", plus the 6.3" set App Store Connect requires). `appstore/take_screenshots.sh` retakes them.
- `docs/`: support page and privacy policy, served by GitHub Pages at
  https://danfoygel.github.io/camerae/.
- `App/PrivacyInfo.xcprivacy`: privacy manifest (declares the `UserDefaults` use for Home and
  recent places). Update it if the app adds tracking, data collection or another required-reason API.

## Not done yet

- More states (the IBI/Arcadis 511 adapter reuses Nevada's code shape for about 10 more
  states).
- Checking the CarPlay and in-motion rules before any driving-mode features.
