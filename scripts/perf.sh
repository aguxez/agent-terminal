#!/usr/bin/env bash
# Long-conversation benchmark (docs/workloop/PERFORMANCE.md): opens a 600-turn zen log and
# a goal of 1,000 messages in a profile build on a device, flings through each
# and streams output at its end, then prints build and raster times per phase.
#
#   scripts/perf.sh <adb serial>      e.g. emulator-5576
#
# Raw numbers land in app/build/perf/long_log.json.
set -euo pipefail

serial="${1:-${ANDROID_SERIAL:-}}"
if [ -z "$serial" ]; then
  echo "usage: scripts/perf.sh <adb serial>" >&2
  exit 2
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=env.sh
. "$root/scripts/env.sh"

cd "$root/app"
# Built apart from the run: an emulator running beside gradle is killed by the
# worker's memory limit, so on a host that limits memory start it after the build.
apk=build/app/outputs/flutter-apk/app-profile.apk
if [ ! -f "$apk" ] || [ -n "$(find lib integration_test test/support -newer "$apk" -name '*.dart' -print -quit)" ]; then
  flutter build apk --no-pub --profile --target=integration_test/long_log_perf_test.dart
fi
flutter drive --no-pub --profile -d "$serial" \
  --use-application-binary="$apk" \
  --driver=test_driver/perf_driver.dart \
  --target=integration_test/long_log_perf_test.dart

python3 - <<'PY'
import json

data = json.load(open("build/perf/long_log.json"))
cols = ["frames", "build_p50_ms", "build_p90_ms", "build_p99_ms", "raster_p50_ms", "raster_p90_ms", "raster_p99_ms", "missed"]
print(f"{'phase':16}" + "".join(f"{c.replace('_ms', ''):>12}" for c in cols))
for phase, row in data.items():
    print(f"{phase:16}" + "".join(f"{row[c]:>12.1f}" if isinstance(row[c], float) else f"{row[c]:>12}" for c in cols))
PY
