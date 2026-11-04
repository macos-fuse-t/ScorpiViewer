#!/bin/sh
set -eu
test_dir=$(CDPATH= cd "$(dirname "$0")" && pwd)
test_binary=$(mktemp -t scorpi-viewer-display-crop-test)
trap 'rm -f "$test_binary"' EXIT
xcrun clang -fobjc-arc -fblocks -Wall -Wextra -Werror -UNDEBUG \
    -framework Foundation -framework Metal -framework IOSurface \
    "$test_dir/display_surface_crop_test.m" -o "$test_binary"
"$test_binary" "$test_dir/../ScorpiViewer/Shaders.metal"
