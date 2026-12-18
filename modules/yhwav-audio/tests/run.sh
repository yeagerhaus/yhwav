#!/bin/sh
# Native audio tests (macOS host, offline rendering; no device or audio hardware needed).
# Compiles each suite against the real module sources it covers and runs it.
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../ios"
out="$(mktemp -d "${TMPDIR:-/tmp}/yhwav-audio-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT

swiftc -O -parse-as-library -o "$out/clock" "$here/PlaybackClockTests.swift" "$src/PlaybackClock.swift"
swiftc -O -parse-as-library -o "$out/limiter" "$here/LimiterTests.swift" "$src/AudioDSPState.swift"

status=0
"$out/clock" || status=1
"$out/limiter" || status=1
exit $status
