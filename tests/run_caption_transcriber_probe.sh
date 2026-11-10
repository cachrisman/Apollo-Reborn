#!/bin/sh

set -eu

# Compile ApolloCaptionTranscriber.swift with the probe as a macOS executable and run it on an audio file.
# Usage: sh tests/run_caption_transcriber_probe.sh <audio file>
if [ "$#" -lt 1 ]; then
    echo "usage: sh tests/run_caption_transcriber_probe.sh <audio file>" >&2
    exit 2
fi

test_repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_build_dir=$(mktemp -d "${TMPDIR:-/tmp}/apollo-caption-transcriber-probe.XXXXXX")
test_binary="$test_build_dir/caption_transcriber_probe"
trap 'rm -f -- "$test_binary" "$test_build_dir/main.swift"; rmdir -- "$test_build_dir"' EXIT HUP INT TERM

cp "$test_repo_root/tests/caption_transcriber_probe.swift" "$test_build_dir/main.swift"

xcrun -sdk macosx swiftc -O \
    "$test_repo_root/src/ApolloCaptionTranscriber.swift" \
    "$test_build_dir/main.swift" \
    -o "$test_binary"

status=0
"$test_binary" "$1" || status=$?
exit "$status"
