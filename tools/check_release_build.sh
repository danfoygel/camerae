#!/bin/sh
# Fails if a built Release app has any trace of BugFiler or the vehicle detector, which are for Debug builds only
# (README, "Bug reports" and "Vehicle boxes").
#   tools/check_release_build.sh build/release/Build/Products/Release-iphonesimulator/Camerae.app
set -eu

app="$1"
[ -f "$app/Info.plist" ] || { echo "No built app at $app" >&2; exit 1; }

found=$(
  find "$app" -name 'BugFiler_*'
  find "$app" -type f -exec sh -c 'for f; do if strings -a "$f" | grep -qi bugfiler; then echo "$f"; fi; done' _ {} +
  plutil -p "$app/Info.plist" | grep -oE 'BugReportToken|BugFiler[A-Za-z]*' || true
)
[ -z "$found" ] || { echo "BugFiler is in the Release build:" >&2; echo "$found" >&2; exit 1; }
found=$(find "$app" -name 'VehicleDetector*')
[ -z "$found" ] || { echo "The vehicle detector is in the Release build:" >&2; echo "$found" >&2; exit 1; }
echo "No BugFiler or vehicle detector in $app"
