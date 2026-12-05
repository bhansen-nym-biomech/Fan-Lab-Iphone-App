#!/bin/sh
set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo 'Usage: run-simulator.sh SIMULATOR_UDID [INSTALLED_BENCHMARK_BUNDLE_ID]' >&2
    exit 2
fi
simulator=$1
export MATCH_TEST_APP_ID=${2:-com.example.fanlab.opensidebenchmark}
app=$(xcrun simctl get_app_container "$simulator" "$MATCH_TEST_APP_ID" app)
data=$(xcrun simctl get_app_container "$simulator" "$MATCH_TEST_APP_ID" data)
MATCH_TEST_INPUT=$(python3 - "$app" "$data" <<'PY'
import json
import sys
from pathlib import Path

app, data = map(Path, sys.argv[1:])
config = json.loads((app / "benchmark-config.json").read_text())
motion = data / "Documents/OpenSide"
field = config.get("fixtureDirectory")
if not config.get("replayRigManifestSHA256") or not config.get("matchLibraryManifestSHA256"):
    print("skip: Generate the benchmark with --rigs and --match-library.")
elif field and any((app / field).glob("*.input.json")):
    print("fixture-1")
elif (motion / "latest-motion.json").is_file() and any((motion / name).is_file() for name in ("last-success.json", "latest.json")):
    print("last-swing")
else:
    print("skip: Install a development build with a reconstruction fixture, or save a swing in this simulator.")
PY
)
export MATCH_TEST_INPUT
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
output="$here/../../../build-openside-ui-tests"
mkdir -p "$output"
cp "$here/ComparisonTests.swift" "$here/CameraLibraryReplayTests.swift" "$here/TestHost.swift" "$here/../RigidBatTrack.swift" "$here/RigidBatTrackTests.swift" "$output/"
cp "$here/../LiveSwingMovieWriter.swift" "$here/LiveSwingMovieWriterTests.swift" "$output/"
cp "$here/../FavoriteMetChallenge.swift" "$here/FavoriteMetChallengeTests.swift" "$here/FavoriteMetUITests.swift" "$output/"
cp "$here/../FavoriteMetTrackingQuality.swift" "$output/"
cp "$here/../FavoriteMetCompetition.swift" "$here/FavoriteMetCompetitionTests.swift" "$output/"
xcodegen generate --spec "$here/project.yml" --project-root "$output" --project "$output" --quiet
xcodebuild test -project "$output/SwingMatchUITests.xcodeproj" -scheme SwingMatchUITests \
    -destination "platform=iOS Simulator,id=$simulator" -parallel-testing-enabled NO \
    -derivedDataPath "$output/DerivedData"
