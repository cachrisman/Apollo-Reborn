#!/bin/sh

set -eu

# Build the Foundation-only auto-captions sources as a macOS executable and run it.
# SOURCES: space-separated file names relative to src/ (later tasks append to it).
SOURCES="ApolloRedditVideoAudio.m ApolloCaptionTrack.m ApolloAutoCaptionsPolicy.m ApolloAutoCaptionsService.m"

test_repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_build_dir=$(mktemp -d "${TMPDIR:-/tmp}/apollo-auto-captions-tests.XXXXXX")
test_binary="$test_build_dir/auto_captions_tests"
trap 'rm -f -- "$test_binary"; rmdir -- "$test_build_dir"' EXIT HUP INT TERM

set --
for source_name in $SOURCES; do
    set -- "$@" "$test_repo_root/src/$source_name"
done

xcrun --sdk macosx clang -fobjc-arc -fblocks -Wall -Wextra -Werror \
    -DAPOLLO_AUTOCAPTIONS_HOST_TESTS=1 \
    -framework Foundation \
    -I "$test_repo_root/src" \
    "$@" \
    "$test_repo_root/tests/auto_captions_tests.m" \
    -o "$test_binary"

"$test_binary" "$test_repo_root/tests/fixtures/auto_captions"
