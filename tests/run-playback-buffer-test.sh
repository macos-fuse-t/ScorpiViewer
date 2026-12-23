#!/bin/sh
set -eu
test_dir=$(CDPATH= cd "$(dirname "$0")" && pwd)
test_binary=$(mktemp -t scorpi-viewer-playback-buffer-test)
trap 'rm -f "$test_binary"' EXIT
xcrun clang -O1 -g -Wall -Wextra -UNDEBUG -fsanitize=address,undefined \
    "$test_dir/playback_buffer_test.c" -o "$test_binary"
"$test_binary"
