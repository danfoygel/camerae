# Camerae's notes for bugflow

bugflow (github.com/danfoygel/bugflow) triages bug reports, fixes approved ones and reviews PRs. Each `##` section
below goes into one of its prompts, read from main; `.github/bugflow.json` has the values. There's no CLAUDE.md:
`README.md` is the source for how the app works, and these notes only say what each step should look at.

## About

Camerae is Dan's iPhone app (SwiftUI, iOS 18+), on the App Store: highway traffic cameras around you and along a
driving route, with live video as a subscription. It has no server: a daily workflow here publishes the camera catalog
to danfoygel/camerae-catalog, which the app downloads. This code repo is public. Reports are issues in the private
danfoygel/camerae-bugs, filed by hand or with the bug button in Debug builds (BugFiler; README, "Bug reports"), plus
the weekly audit's here, labeled `audit`. The fixer writes the PRs; Dan, or the risk check, merges them.

## Triage

- A camera missing, extra or out of order on a route: README's "Matching rules", then
  `CamCore/Sources/CamCore/RouteMatcher.swift` and `RoadRef.swift`. Say which rule the camera hit.
- A camera missing everywhere, misplaced or misnamed, or a dead stream: README's "The catalog" and
  `tools/build_catalog.py`. The catalog in use is danfoygel/camerae-catalog's `v1/cameras.json`; the one bundled here
  is only the first-launch fallback.
- A gray or "unavailable" picture: `PlaceholderDetector.swift` and `FeedHealth.swift`.
- Video, the trial and the paywall: `App/Model/VideoAccess.swift`, `LivePlayback.swift`, `VideoTrial.swift`. Tapping
  "free trial" in the paywall's headline adds 72 hours on purpose.
- Not bugs: a DOT's own camera being down or stale, Illinois having snapshots only, a dead stream taking up to a week
  to drop out of the catalog.
- More states, CarPlay and other new features are requests: say what they'd take, and leave the call to Dan.
- An `audit` issue comes from reading the code, not running it: check the finding against main before planning, and
  leave its `<!-- audit-id: … -->` marker alone.

## Review

- `Camerae.xcodeproj` is generated: project changes belong in `project.yml`.
- Matching, parsing and trial logic goes in CamCore, with a test that fails without the fix.
- App Store builds in use read `v1/cameras.json`: a catalog change must still decode in them, and a breaking one needs
  a new schema version (README, "Schema versions").
- `-showPaywall`, `-resetVideoTrial`, `-videoTrialSeconds`, `-openCamera` and setting `VideoAccess.isUnlocked` to true
  must stay inside `#if DEBUG`.
- BugFiler stays out of Release builds: `BugFilerUI` is imported and used only inside `#if DEBUG`, and `project.yml`
  keeps its `EXCLUDED_SOURCE_FILE_NAMES`. A new screen gets `.reportsBugs()`, or `BugReportButton` without a
  navigation bar.
- One shared `AVPlayer` plays at a time, and snapshots refresh only while on screen: watch for work that keeps running
  off screen.
- A change to what the app reads, stores or sends must keep `App/PrivacyInfo.xcprivacy`, `docs/privacy.html` and
  `appstore/listing.md`'s privacy answers true.
- A change to a rule README describes updates README.

## Risk

Read closely; a sound change here is still low risk:
- `App/Model/VideoAccess.swift` and `CamCore/Sources/CamCore/VideoTrial.swift`: who gets video, and the keychain items
  that hold the trial, which must keep reading what older builds wrote.
- `tools/build_catalog.py` and `tools/check_catalog.py`: they run unattended every day and reach every installed copy.
- `CamCore/Sources/CamCore/Catalog.swift` and `App/Model/CatalogStore.swift`: the catalog's format and its cache.
- Location (`App/Model/HomeLocation.swift`, `RecentPlaces.swift`, `PlaceSearch.swift`): it stays on the phone, apart
  from what MapKit needs.

Always high: `.github/`, product IDs and prices (`Camerae.storekit`), and signing, bundle ID or usage descriptions in
`project.yml`.

## Fix

- Build for the Simulator only. Never install on or touch a physical iPhone, archive, upload to App Store Connect, run
  the Catalog workflow or push to danfoygel/camerae-catalog.
- Leave `catalog/cameras.json` alone unless the report is about it: it's refreshed at a release.
- Screenshots: use only the simulator named `bugflow-Camerae`, an iPhone 17, created if missing. After `verify`:

  ```bash
  ID=com.danfoygel.camerae
  UDID=$(xcrun simctl list devices | grep -m1 'bugflow-Camerae (' | grep -oE '[0-9A-F-]{36}')
  [ -n "$UDID" ] || UDID=$(xcrun simctl create bugflow-Camerae "iPhone 17")
  xcrun simctl boot "$UDID" 2>/dev/null; xcrun simctl bootstatus "$UDID" -b >/dev/null
  xcrun simctl install "$UDID" build/Build/Products/Debug-iphonesimulator/Camerae.app
  xcrun simctl privacy "$UDID" grant location $ID
  xcrun simctl location "$UDID" set 37.7749,-122.4194
  # the home map around San Francisco
  xcrun simctl launch --terminate-running-process "$UDID" $ID; sleep 12
  xcrun simctl io "$UDID" screenshot map.png
  # a planned route with its camera list
  xcrun simctl launch --terminate-running-process "$UDID" $ID -from "San Francisco, CA" -to "Reno, NV"; sleep 14
  xcrun simctl io "$UDID" screenshot route.png
  # a camera's card with live video
  xcrun simctl launch --terminate-running-process "$UDID" $ID -openCamera ca-d3-83; sleep 30
  xcrun simctl io "$UDID" screenshot camera.png
  # if nothing opened: it logs a line when the camera isn't there
  xcrun simctl spawn "$UDID" log show --last 2m --predicate 'subsystem == "com.camerae.app"'
  ```

  With `-from`/`-to`, `-openCamera` expands that camera's row on the route, and also takes the site's number there
  (`-openCamera 5`). `ca-d3-83` (Hwy 99 at Mack, Sacramento) had a clear live picture on Dec 26, 2026, but a stream
  can answer and still show no picture, so look at one shot before taking a set. `-vehicleBoxes YES` turns on the
  vehicle boxes.

  The data is live (MapKit, DOT cameras), so there's no sign to wait on: if a shot shows a spinner, take it again.
  Other places work too: `-from`/`-to` take any address. The paywall needs a tap; without a way to tap, add a launch
  argument inside `#if DEBUG` in the fix's PR. The paywall can't load its products when launched this way (`simctl`
  skips the StoreKit file): say so in the PR.
- **To try it** in the "Fix ready" comment: the place or route to enter, and what should now show.

## Ship

- `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml` are App Store versions: leave them alone unless
  asked. When main moved them too, take main's.

## Audit

Weekly, and public: this repo is public, so its issues are too.

- Worst for this app: a leak of someone's location, Home or places; a bad catalog reaching every phone, or the
  workflow's deploy key being exposed; a subscriber locked out of video; a crash at launch.
- Go through: `tools/` and `.github/workflows/` (feed data is untrusted input); CamCore; the catalog's download and
  cache; the trial and subscription; playback and snapshots (battery, data, timers left running); the views.
- Not bugs: the trial's 72-hour extension link, the trial being per device, DOT feeds being down or slow, MapKit's
  limits, the undocumented Nevada endpoint (README says so), Python scripts with no tests.
- High: any of the worst cases above. Medium: wrong cameras or behavior a user would notice, or a real battery or data
  cost. Low: minor but real.
- Never put a token, key, device ID, address or person's name in an issue.

## Privacy

The code repo is public; the reports are private. Nothing from a report goes into a commit, PR, branch name, code
comment or test: no names, home or other addresses, routes someone drove, dates, screenshots, quotes or log lines.
Describe problems in neutral terms and test with public places ("a route from San Francisco to Reno").
